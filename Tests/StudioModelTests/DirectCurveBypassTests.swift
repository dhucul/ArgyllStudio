import XCTest
@testable import ArgyllCore
@testable import ArgyllStudio

final class DirectCurveBypassTests: XCTestCase {
    private enum Failure: Error { case apply, verify, read }

    private func simulatedGray(_ table: MonitorGammaTable) -> Double {
        40 * Double(table.channels[0].last!)
    }

    @MainActor
    func testEachExposureRestoresBeforeReturning() async throws {
        var events: [String] = []
        let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { table in events.append(table.channels[0].last == 1 ? "linear" : "dim") },
                                       verifyTable: { _ in events.append("verify") },
                                       restore: { events.append("restore") })
        for value in 1...2 {
            events.removeAll()
            let result = try await bypass.measure(gray: simulatedGray) { events.append("read"); return value }
            XCTAssertEqual(result, value)
            XCTAssertEqual(events, ["linear", "verify", "verify", "dim", "verify", "verify",
                                    "linear", "verify", "verify", "read", "verify", "restore"])
        }
    }

    @MainActor
    func testPartialAssignmentAndVerificationFailuresRestoreWithoutSaving() async throws {
        for failure in [Failure.apply, .verify, .read] {
            var reads = 0, restores = 0
            let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in if failure == .apply { throw failure } },
                                           verifyTable: { _ in if failure == .verify { throw failure } },
                                           restore: { restores += 1 })
            do {
                try await bypass.measure(gray: simulatedGray) {
                    reads += 1
                    if failure == .read { throw failure }
                }
                XCTFail("Expected failure")
            } catch { XCTAssertEqual(error as? Failure, failure) }
            XCTAssertEqual(reads, failure == .read ? 1 : 0)
            XCTAssertEqual(restores, 1)
        }
    }

    @MainActor
    func testCurveChangeDuringReadDiscardsSample() async throws {
        var linear = true, restored = false
        let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in}, verifyTable: { _ in if !linear { throw Failure.verify } },
                                       restore: { restored = true })
        do {
            try await bypass.measure(gray: simulatedGray) { linear = false }
            XCTFail("An unverified sample was accepted")
        } catch Failure.verify {}
        XCTAssertTrue(restored)
    }

    @MainActor
    func testCancellationRestoresAndSurfacesRestoreFailures() async throws {
        for failRestore in [false, true] {
            var restores = 0
            let operation = Task { @MainActor in
                let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in}, verifyTable: { _ in}, restore: {
                    restores += 1
                    if failRestore { throw NativeDisplayRestoreError(message: "Restore failed") }
                })
                try await bypass.measure(gray: self.simulatedGray) {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                }
            }
            do {
                try await operation.value
                XCTFail("Expected cancellation or restoration error")
            } catch {
                XCTAssertTrue(failRestore ? error is NativeDisplayRestoreError : error is CancellationError)
            }
            XCTAssertEqual(restores, 1)
        }
    }

    @MainActor
    func testOpticalCheckRejectsUnchangedUnstableAndInvalidGrayWithoutTakingSample() async throws {
        for levels in [[40.0, 40, 40], [40, 24, 35], [40, 0, 40], [40, .nan, 40], [0.4, 0.2, 0.4]] {
            var probes = levels
            var restores = 0
            let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in },
                                           verifyTable: { _ in }, restore: { restores += 1 })
            do {
                try await bypass.measure(gray: { _ in probes.removeFirst() }) { XCTFail("Took an unverified sample") }
                XCTFail("Accepted an unreliable optical check")
            } catch is ArgumentError {}
            XCTAssertEqual(restores, 1)
            XCTAssertTrue(probes.isEmpty)
        }
    }

    @MainActor
    func testPendingRecoveryIsBlockedUntilJournalIsCleared() throws {
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try Data("pending".utf8).write(to: journal)
        defer { try? FileManager.default.removeItem(at: journal) }
        XCTAssertThrowsError(try NativeColorSyncCalibration.requireNoPendingRecovery(at: journal))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
        try FileManager.default.removeItem(at: journal)
        XCTAssertNoThrow(try NativeColorSyncCalibration.requireNoPendingRecovery(at: journal))
    }

    @MainActor
    func testCoreGraphicsAlreadyLinearStillRequiresOpticalResponseAndRestores() async throws {
        let linear = try MonitorGammaTable.identity(count: 256)
        var current = linear, writes: [Float] = []
        let bypass = DirectCurveBypass.coreGraphics(original: linear, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { current }, write: { current = $0; writes.append($0.channels[0].last!) })
        do {
            try await bypass.measure(gray: { _ in 40 }) { XCTFail("Readback alone must not pass") }
            XCTFail("Expected an optical failure")
        } catch is ArgumentError {}
        XCTAssertEqual(writes, [0.8, 1])
        XCTAssertTrue(current.matches(linear, tolerance: 0))
    }

    private func rounded(_ table: MonitorGammaTable, bits: Int) throws -> MonitorGammaTable {
        let levels = Float((1 << bits) - 1)
        return try MonitorGammaTable(channels: table.channels.map { channel in
            channel.map { ($0 * levels).rounded() / levels }
        })
    }

    @MainActor
    func testLowerPrecisionCurveWritesAreVerifiedAndRestored() async throws {
        let linear = try MonitorGammaTable.identity(count: 1024)
        for bits in [8, 9, 10, 11, 12, 16] {
            let original = try rounded(linear.scaled(by: 0.95), bits: bits)
            var current = original, writes = 0
            let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
                checkProfile: {}, read: { current }, write: { current = try self.rounded($0, bits: bits); writes += 1 })
            let actual = try await bypass.measure(gray: { _ in self.simulatedGray(current) }) { current }
            XCTAssertEqual(actual.channels, try rounded(linear, bits: bits).channels)
            XCTAssertEqual(current.channels, original.channels)
            XCTAssertEqual(writes, 4)
        }
    }

    @MainActor
    func testFailedWriteCanRestoreAnAlreadyRoundedDimmedTable() async throws {
        let linear = try MonitorGammaTable.identity(count: 1024)
        var current = linear, writes = 0
        let bypass = DirectCurveBypass.coreGraphics(original: linear, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { current }, write: { table in
                current = try self.rounded(table, bits: 10)
                writes += 1
                if writes == 1 { throw Failure.apply }
            })
        do {
            try await bypass.measure(gray: simulatedGray) { XCTFail("Measurement after failed write") }
            XCTFail("Expected the write failure")
        } catch Failure.apply {}
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(current.channels, linear.channels)
    }

    @MainActor
    func testChangingOneChannelAfterRoundedReadbackPreventsRollback() async throws {
        let linear = try MonitorGammaTable.identity(count: 1024)
        let original = try rounded(linear.scaled(by: 0.95), bits: 10)
        var current = original, writes = 0
        let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { current }, write: { current = try self.rounded($0, bits: 10); writes += 1 })
        var changed = try rounded(linear.scaled(by: 0.8), bits: 10).channels
        changed[1][1023] -= 1.0 / 1023
        do {
            try await bypass.measure(gray: { table in
                if !table.matches(linear) { current = try MonitorGammaTable(channels: changed) }
                return self.simulatedGray(table)
            }) { XCTFail("Read after external curve change") }
            XCTFail("Expected ownership failure")
        } catch is NativeDisplayRestoreError {}
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(current.channels, changed)
    }

    @MainActor
    func testDifferentRoundingPatternAfterWriteIsNotTreatedAsOwned() async throws {
        let linear = try MonitorGammaTable.identity(count: 1024)
        let original = try rounded(linear.scaled(by: 0.9), bits: 10)
        let external = try rounded(linear, bits: 8)
        var current = original
        let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { current }, write: { current = try self.rounded($0, bits: 10) })
        do {
            try await bypass.measure(gray: simulatedGray) { current = external }
            XCTFail("Expected external curve change")
        } catch is NativeDisplayRestoreError {}
        XCTAssertEqual(current.channels, external.channels)
    }

    @MainActor
    func testCoreGraphicsPreservesSmallExternalChangeAndReportsFailedOwnership() async throws {
        let linear = try MonitorGammaTable.identity(count: 256)
        let original = try linear.scaled(by: 0.95)
        let external = try linear.scaled(by: 0.999)
        var current = original, writes = 0
        let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { current }, write: { current = $0; writes += 1 })
        do {
            try await bypass.measure(gray: simulatedGray) { current = external }
            XCTFail("Accepted an externally modified table")
        } catch is NativeDisplayRestoreError {}
        XCTAssertTrue(current.matches(external, tolerance: 0))
        XCTAssertEqual(writes, 3)
    }

    @MainActor
    func testCoreGraphicsDoesNotWriteWhenReadbackIsUnavailable() async throws {
        let linear = try MonitorGammaTable.identity(count: 256)
        let original = try linear.scaled(by: 0.9)
        var current = original, readable = true, writes = 0
        let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
            checkProfile: {}, read: { guard readable else { throw Failure.read }; return current },
            write: { current = $0; writes += 1 })
        do {
            try await bypass.measure(gray: simulatedGray) { readable = false }
            XCTFail("Restored without verifying ownership")
        } catch is NativeDisplayRestoreError {}
        XCTAssertEqual(writes, 3)
    }

    @MainActor
    func testPartialCoreGraphicsWriteRestoresOnlyKnownTables() async throws {
        let linear = try MonitorGammaTable.identity(count: 256)
        let original = try linear.scaled(by: 0.9)
        let external = try linear.scaled(by: 0.799)
        for replaced in [false, true] {
            var current = original, writes = 0
            let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
                checkProfile: {}, read: { current }, write: { table in
                    writes += 1
                    current = table
                    if writes == 2 {
                        if replaced { current = external }
                        throw Failure.apply
                    }
                })
            do {
                try await bypass.measure(gray: simulatedGray) { XCTFail("Read despite a failed write") }
                XCTFail("Expected failure")
            } catch {
                XCTAssertTrue(replaced ? error is NativeDisplayRestoreError : error is Failure)
            }
            XCTAssertEqual(writes, replaced ? 2 : 3)
            XCTAssertTrue(current.matches(replaced ? external : original, tolerance: 0))
        }
    }

    @MainActor
    func testCancellationDuringDimmedProbeRestoresBeforeExiting() async throws {
        let linear = try MonitorGammaTable.identity(count: 256)
        let original = try linear.scaled(by: 0.95)
        var current = original
        let operation = Task { @MainActor in
            let bypass = DirectCurveBypass.coreGraphics(original: original, linear: linear, backup: FileManager.default.temporaryDirectory,
                checkProfile: {}, read: { current }, write: { current = $0 })
            try await bypass.measure(gray: { table in
                if !table.matches(linear) { withUnsafeCurrentTask { $0?.cancel() } }
                return self.simulatedGray(table)
            }) { XCTFail("Cancelled before user reading") }
        }
        do {
            try await operation.value
            XCTFail("Ignored cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(current.matches(original, tolerance: 0))
    }

    @MainActor
    func testTemporaryXDRProfilePreservesOriginalCCMXBindingOnlyWhileVerified() throws {
        var assigned = true
        let setup = NativeCorrectionSetup(display: "XDR", preset: "active-profile:original")
        let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in},
                                       verifyTable: { _ in if !assigned { throw Failure.verify } },
                                       restore: {}, originalSetup: setup)
        XCTAssertNoThrow(try bypass.validateCorrection(setup, display: 1))
        XCTAssertThrowsError(try bypass.validateCorrection(.init(display: "other", preset: setup.preset), display: 1))
        XCTAssertThrowsError(try bypass.validateCorrection(.init(display: setup.display, preset: "other"), display: 1))
        assigned = false
        XCTAssertThrowsError(try bypass.validateCorrection(setup, display: 1))
    }

    @MainActor
    func testBypassedProfileMustEmbedLinearVideoCurves() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map { rgb in
            let r = pow(rgb.x, 2.2), g = pow(rgb.y, 2.2), b = pow(rgb.z, 2.2)
            let xyz = SIMD3(41.24 * r + 35.76 * g + 18.05 * b,
                            21.26 * r + 71.52 * g + 7.22 * b,
                            1.93 * r + 11.92 * g + 95.05 * b)
            return MonitorPatchReading(rgb: rgb, xyz: xyz)
        })
        let bypass = DirectCurveBypass(linear: try .identity(count: 256), apply: { _ in}, verifyTable: { _ in}, restore: {})
        func profile(_ table: MonitorGammaTable?) throws -> Data {
            try NativeMonitorProfile.make(name: "Test display", display: response, calibration: table)
        }
        let linear = try profile(bypass.linear)
        let scaled = try profile(bypass.linear.scaled(by: 0.9))
        let missing = try profile(nil)
        XCTAssertNoThrow(try bypass.verifyProfile(linear))
        XCTAssertThrowsError(try bypass.verifyProfile(scaled))
        XCTAssertThrowsError(try bypass.verifyProfile(missing))
    }

    func testOnlyBypassedReadingsAreMarkedInHistoryAndCSV() throws {
        let sample = NativeMeterReading(x: 95, y: 100, z: 109, spectrum: [], minimumChromaticityLuminance: 0)
        let normal = WhiteReading(native: sample, instrument: "Fixture")
        let bypass = WhiteReading(native: sample, instrument: "Fixture", calibrationCurvesBypassed: true)
        XCTAssertEqual(normal.method, "Direct USB")
        let saved = try JSONDecoder().decode(WhiteReading.self, from: JSONEncoder().encode(bypass))
        XCTAssertEqual(saved.method, "Direct USB · Curves bypassed")
        XCTAssertTrue(WhiteReading.csv([saved]).contains("Direct USB · Curves bypassed"))
        XCTAssertEqual(normal.luminance, saved.luminance)
    }
}
