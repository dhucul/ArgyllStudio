import ColorSync
import CoreGraphics
import XCTest
import simd
@testable import ArgyllCore

final class NativeMonitorWorkflowTests: XCTestCase {
    private let primaries = simd_double3x3(columns: (
        SIMD3(41.24, 21.26, 1.93), SIMD3(35.76, 71.52, 11.92), SIMD3(18.05, 7.22, 95.05)
    ))

    private func measured(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        primaries * SIMD3(pow(rgb.x, 2.4), pow(rgb.y, 2.4), pow(rgb.z, 2.4))
    }

    func testNativeCalibrationInvertsMeasuredRampsAndLimitsWhiteHeadroom() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let target = MonitorCalibrationTarget(luminance: 80, whitePoint: .d65, tone: .gamma22)
        let plan = try response.calibration(to: target, count: 101)
        let end = SIMD3<Double>(plan.table.channels.map { Double($0[100]) })
        XCTAssertEqual(measured(end).y, 80, accuracy: 0.9)
        let middle = SIMD3<Double>(plan.table.channels.map { Double($0[50]) })
        XCTAssertEqual(measured(middle).y, 80 * pow(0.5, 2.2), accuracy: 0.6)
        XCTAssertLessThan(try XCTUnwrap(monitorChromaticityError(measured(end), plan.white)), 0.002)
        XCTAssertTrue(plan.table.channels.allSatisfy { zip($0, $0.dropFirst()).allSatisfy { $0 <= $1 } })
        let beyond = MonitorCalibrationTarget(luminance: 200, whitePoint: .d65, tone: .gamma24)
        let limited = try response.calibration(to: beyond, count: 101)
        XCTAssertTrue(limited.limitedByWhiteHeadroom)
        XCTAssertLessThanOrEqual(limited.white.y, 101)
    }

    func testGeneratedProfileLoadsInColorSyncAndCarriesItsCalibration() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let gamma = try MonitorGammaTable.identity(count: 256).scaled(by: 0.8)
        let bytes = try NativeMonitorProfile.make(name: "Métrique D65", display: response, calibration: gamma)
        XCTAssertNotNil(CGColorSpace(iccData: bytes as CFData))
        let colorSync = try XCTUnwrap(ColorSyncProfileCreate(bytes as CFData, nil)?.takeRetainedValue())
        let description = ColorSyncProfileCopyDescriptionString(colorSync)?.takeRetainedValue() as String?
        XCTAssertEqual(description, "Métrique D65")
        let pcs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericXYZ))
        let source = try XCTUnwrap(CGColorSpace(iccData: bytes as CFData))
        let white = try XCTUnwrap(CGColor(colorSpace: source, components: [1, 1, 1, 1]))
        let xyz = try XCTUnwrap(white.converted(to: pcs, intent: .relativeColorimetric, options: nil)?.components)
        XCTAssertEqual(xyz[0], 0.9642, accuracy: 0.01)
        XCTAssertEqual(xyz[1], 1, accuracy: 0.01)
        XCTAssertEqual(xyz[2], 0.8249, accuracy: 0.01)
        let luminance = try XCTUnwrap(ColorSyncProfileCopyTag(colorSync, "lumi" as CFString)?.takeRetainedValue() as Data?)
        let luminanceXYZ = luminance.withUnsafeBytes { bytes in
            [8, 12, 16].map { offset in
                Double(Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self))) / 65_536
            }
        }
        XCTAssertEqual(luminanceXYZ[0], 0)
        XCTAssertEqual(luminanceXYZ[1], response.white.y, accuracy: 1.0 / 65_536)
        XCTAssertEqual(luminanceXYZ[2], 0)
        var count = 0
        let curveData = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(colorSync, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, 256)
        XCTAssertEqual(curveData.count, 3 * count * MemoryLayout<Float>.size)
        let red = curveData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: (count - 1) * MemoryLayout<Float>.size, as: Float.self) }
        XCTAssertEqual(red, 0.8, accuracy: 0.0001)
    }

    func testHoldoutEvaluatesSerializedICCInAbsoluteXYZ() throws {
        let model = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let input = [SIMD3(repeating: 0.06), SIMD3(0.7, 0.4, 0.2), SIMD3(repeating: 1.0)]
        let profile = try NativeMonitorProfile.make(name: "Holdout", display: model, calibration: nil)
        let predicted = try NativeMonitorProfile.predict(input, using: profile, whiteY: model.white.y)
        for (value, rgb) in zip(predicted, input) {
            let expected = model.predict(rgb: rgb)
            XCTAssertEqual(value.y, expected.y, accuracy: 0.075)
            XCTAssertLessThan(try XCTUnwrap(monitorChromaticityError(value, expected)), 0.0002)
        }
        XCTAssertThrowsError(try NativeMonitorProfile.predict(input, using: Data(), whiteY: model.white.y))
    }

    func testCCMXCorrectedColorimeterChartChangesTheExportedICC() throws {
        let correction = try CorrectionDocument(text: """
        CCMX
        NUMBER_OF_FIELDS 3
        BEGIN_DATA_FORMAT
        XYZ_X XYZ_Y XYZ_Z
        END_DATA_FORMAT
        NUMBER_OF_SETS 3
        BEGIN_DATA
        1.06 0 0
        0 1.04 0
        0 0 0.96
        END_DATA
        """)
        func expected(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
            xyz * SIMD3(1.06, 1.04, 0.96)
        }
        let rawChart = MonitorCharacterization.chart.map { MonitorPatchReading(rgb: $0, xyz: measured($0)) }
        let chart = try rawChart.map { patch in
            let raw = NativeMeterReading(x: patch.xyz.x, y: patch.xyz.y, z: patch.xyz.z, spectrum: [],
                                         minimumChromaticityLuminance: 0)
            let sample = try correction.correctedReading(raw)
            return MonitorPatchReading(rgb: patch.rgb, xyz: SIMD3(sample.x, sample.y, sample.z))
        }
        let corrected = try MonitorCharacterization(readings: chart)
        let uncorrected = try MonitorCharacterization(readings: rawChart)
        let icc = try NativeMonitorProfile.make(name: "CCMX fixture", display: corrected, calibration: nil)
        let rawICC = try NativeMonitorProfile.make(name: "CCMX fixture", display: uncorrected, calibration: nil)
        let white = SIMD3<Double>(repeating: 1)
        XCTAssertEqual(corrected.white.y, expected(measured(white)).y, accuracy: 0.00001)
        let input = [SIMD3(0.18, 0.42, 0.79), white]
        let predicted = try NativeMonitorProfile.predict(input, using: icc, whiteY: corrected.white.y)
        let rawPredicted = try NativeMonitorProfile.predict(input, using: rawICC, whiteY: uncorrected.white.y)
        for (index, rgb) in input.enumerated() {
            let target = expected(measured(rgb))
            XCTAssertEqual(predicted[index].y, target.y, accuracy: 0.1)
            let correctedError = try XCTUnwrap(monitorChromaticityError(predicted[index], target))
            let rawError = try XCTUnwrap(monitorChromaticityError(rawPredicted[index], target))
            XCTAssertLessThan(correctedError, rawError)
        }
    }

    @MainActor
    func testNeutralInstalledGrayNeedsCorrectLuminanceBeforeAndAfterAssignment() async throws {
        let white = MonitorWhitePoint.d65.unitXYZ(measured: .zero) * 120
        let base = try MonitorGammaTable.identity(count: 64)
        func read(_ rgb: SIMD3<Double>, shadow: Double) -> SIMD3<Double> {
            let y = rgb == SIMD3(repeating: 0.06) ? shadow : max(0.1, 120 * rgb.y * rgb.y)
            return white * (y / white.y)
        }
        let wrong = try await MonitorShadowCalibration.refine(
            base: base, targetY: 0.25, minimumY: 0.2, phase: .installedD65,
            read: { read($0, shadow: 1) }, apply: { _ in XCTFail("No table should be accepted") }, progress: { _ in })
        XCTAssertEqual(wrong.report.outcome, .shadowCheckFailed)
        let neutral = try await MonitorShadowCalibration.refine(
            base: base, targetY: 0.25, minimumY: 0.2, phase: .installedD65,
            read: { read($0, shadow: 0.25) }, apply: { _ in XCTFail("No refinement needed") }, progress: { _ in })
        XCTAssertEqual(neutral.report.outcome, .alreadyNeutral)
        let passed = try await MonitorShadowCalibration.verifyInstalledD65(neutral.report, targetY: 0.25, minimumY: 0.2) {
            read($0, shadow: 0.25)
        }
        let failed = try await MonitorShadowCalibration.verifyInstalledD65(neutral.report, targetY: 0.25, minimumY: 0.2) {
            read($0, shadow: 1)
        }
        XCTAssertTrue(passed.passed)
        XCTAssertFalse(failed.passed)
    }

    func testGammaReadbackChecksSamplePositionsFromBothTables() throws {
        let endpoints = try MonitorGammaTable.identity(count: 2)
        let resampled = try MonitorGammaTable.identity(count: 256)
        XCTAssertTrue(endpoints.matches(resampled))
        XCTAssertTrue(resampled.matches(endpoints))

        let shifted = try MonitorGammaTable(channels: [[0, 0.5, 1], [0, 0.47, 1], [0, 0.5, 1]])
        XCTAssertFalse(endpoints.matches(shifted))
        XCTAssertFalse(shifted.matches(endpoints))
    }

    func testICCEncodesMeasuredBlackInItsTransformAndKeepsWhite() throws {
        let coloredBlack = primaries * SIMD3(0.002, 0.003, 0.001)
        let outOfGamutBlack = SIMD3(0.30, 0.40, 0.01)
        let d50 = SIMD3(0.9642, 1.0, 0.8249)
        let pcs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericXYZ))
        for (black, representable) in [(coloredBlack, true), (outOfGamutBlack, false)] {
            let chart = MonitorCharacterization.chart.map {
                MonitorPatchReading(rgb: $0, xyz: measured($0) + black)
            }
            let display = try MonitorCharacterization(readings: chart, minimumBlackLuminance: 0.2)
            let profile = try NativeMonitorProfile.make(name: "Measured black", display: display, calibration: nil)
            let space = try XCTUnwrap(CGColorSpace(iccData: profile as CFData))
            let colorsync = try XCTUnwrap(ColorSyncProfileCreate(profile as CFData, nil)?.takeRetainedValue())
            let tag = try XCTUnwrap(ColorSyncProfileCopyTag(colorsync, "chad" as CFString)?.takeRetainedValue() as Data?)
            let matrix = tag.withUnsafeBytes { bytes in
                (0..<9).map { index in
                    Double(Int32(bigEndian: bytes.loadUnaligned(fromByteOffset: 8 + 4 * index, as: Int32.self))) / 65_536
                }
            }
            func adapt(_ xyz: SIMD3<Double>) -> SIMD3<Double> {
                SIMD3(dot(SIMD3(matrix[0...2]), xyz), dot(SIMD3(matrix[3...5]), xyz), dot(SIMD3(matrix[6...8]), xyz)) / display.white.y
            }
            func convert(level: CGFloat) throws -> [CGFloat] {
                let color = try XCTUnwrap(CGColor(colorSpace: space, components: [level, level, level, 1]))
                return try XCTUnwrap(color.converted(to: pcs, intent: .relativeColorimetric,
                                                     options: [CGColor.conversionBlackPointCompensation: false] as CFDictionary)?.components)
            }
            let encodedBlack = try convert(level: 0)
            let encodedWhite = try convert(level: 1)
            let expectedBlack = representable ? adapt(black) : d50 * (black.y / display.white.y)
            XCTAssertEqual(encodedWhite[1], 1, accuracy: 0.001)
            for channel in 0..<3 {
                XCTAssertEqual(encodedBlack[channel], expectedBlack[channel], accuracy: 0.00005)
                XCTAssertEqual(encodedWhite[channel] / encodedWhite[1], d50[channel], accuracy: 0.00005)
            }
            if representable {
                let gray = try convert(level: 0.06)
                let expectedGray = adapt(display.predict(rgb: SIMD3(repeating: 0.06)))
                for channel in 0..<3 {
                    XCTAssertEqual(gray[channel], expectedGray[channel], accuracy: 0.00005)
                }
            }
        }
    }

    func testBlackSamplesBelowTheMeterRangeStayInTheChartWithoutBecomingAnICCOffset() throws {
        let black = SIMD3(0.01, 0.015, 0.02)
        let chart = MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0) + black)
        }
        let display = try MonitorCharacterization(readings: chart, minimumBlackLuminance: 0.2)
        XCTAssertEqual(display.black, .zero)
        XCTAssertEqual(chart.filter { $0.rgb == .zero }.map(\.xyz), [black, black, black])
    }

    func testTransferCurvesMatchPublishedValuesAndEndpoints() {
        let black = 0.1, white = 120.0
        let references: [(MonitorToneCurve, Double)] = [
            (.gamma22, 0.2176376408), (.gamma24, 0.1894645708),
            (.sRGB, 0.2140411405), (.bt1886, 0.2133796218)
        ]
        for (curve, midpoint) in references {
            XCTAssertEqual(curve.fraction(0, black: black, white: white), 0, accuracy: 1e-12)
            XCTAssertEqual(curve.fraction(0.5, black: black, white: white), midpoint, accuracy: 1e-9)
            XCTAssertEqual(curve.fraction(1, black: black, white: white), 1, accuracy: 1e-12)
        }
        XCTAssertEqual(MonitorToneCurve.sRGB.fraction(0.04045, black: black, white: white), 0.00313080495, accuracy: 1e-11)
        XCTAssertEqual(MonitorToneCurve.bt1886.fraction(0.5, black: 0, white: white), 0.1894645708, accuracy: 1e-9)
    }

    func testReplacementCalibrationPreservesProfileCharacterization() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let original = try NativeMonitorProfile.make(name: "Restore test", display: response, calibration: nil)
        let identity = try MonitorGammaTable.identity(count: 256)
        let first = try NativeMonitorProfile.replacingCalibration(in: original, with: identity)
        let second = try NativeMonitorProfile.replacingCalibration(in: first, with: try identity.scaled(by: 0.99))
        let source = try XCTUnwrap(ColorSyncProfileCreate(original as CFData, nil)?.takeRetainedValue())
        let changed = try XCTUnwrap(ColorSyncProfileCreate(second as CFData, nil)?.takeRetainedValue())
        func tag(_ profile: ColorSyncProfile, _ signature: String) -> Data? {
            ColorSyncProfileCopyTag(profile, signature as CFString)?.takeRetainedValue() as Data?
        }
        for signature in ["desc", "wtpt", "lumi", "chad", "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC"] {
            XCTAssertEqual(tag(source, signature), tag(changed, signature))
        }
        var count = 0
        let embedded = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(changed, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, 256)
        XCTAssertEqual(embedded.count, 3 * count * MemoryLayout<Float>.size)
        let white = embedded.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: (count - 1) * MemoryLayout<Float>.size, as: Float.self)
        }
        XCTAssertEqual(white, 0.99, accuracy: 1.0 / 65535)
    }

    @MainActor
    func testShadowCorrectionMeasuresSixPercentAndKeepsTheRestOfTheTable() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        var active = base
        let result = try await MonitorShadowCalibration.refine(
            base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
            read: { self.shadowReading($0, table: active) },
            apply: { active = $0 }, progress: { _ in }
        )

        XCTAssertEqual(result.report.outcome, .applied)
        let corrected = try XCTUnwrap(result.table)
        XCTAssertEqual(active.channels, corrected.channels)
        XCTAssertLessThan(try XCTUnwrap(result.report.candidateError), 0.75 * (try XCTUnwrap(result.report.baselineError)))
        XCTAssertEqual(try XCTUnwrap(result.report.whiteShift), 0, accuracy: 1e-8)
        XCTAssertEqual(result.report.candidate.filter { $0.rgb == SIMD3(repeating: 0.06) }.count, 4)
        for level in [0.04, 0.08, 0.12, 0.18, 1.0] {
            XCTAssertTrue(result.report.baseline.contains { $0.rgb == SIMD3(repeating: level) })
            XCTAssertTrue(result.report.candidate.contains { $0.rgb == SIMD3(repeating: level) })
        }
        for (before, after) in zip(base.channels, corrected.channels) {
            XCTAssertTrue(zip(after, after.dropFirst()).allSatisfy { $0 <= $1 })
            for index in before.indices {
                let level = Double(index) / Double(before.count - 1)
                if level <= 0.04 || level >= 0.078 { XCTAssertEqual(before[index], after[index]) }
            }
        }

        let characterization = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        func profile(with table: MonitorGammaTable) throws -> ColorSyncProfile {
            let bytes = try NativeMonitorProfile.make(name: "Shadow test", display: characterization, calibration: table)
            return try XCTUnwrap(ColorSyncProfileCreate(bytes as CFData, nil)?.takeRetainedValue())
        }
        let baseProfile = try profile(with: base)
        let correctedProfile = try profile(with: corrected)
        for signature in ["wtpt", "lumi", "rTRC", "gTRC", "bTRC"] {
            let original = try XCTUnwrap(ColorSyncProfileCopyTag(baseProfile, signature as CFString)?.takeRetainedValue() as Data?)
            let revised = try XCTUnwrap(ColorSyncProfileCopyTag(correctedProfile, signature as CFString)?.takeRetainedValue() as Data?)
            XCTAssertEqual(original, revised)
        }
        var count = 0
        let embedded = try XCTUnwrap(ColorSyncProfileCreateDisplayTransferTablesFromVCGT(correctedProfile, &count)?.takeRetainedValue() as Data?)
        XCTAssertEqual(count, corrected.count)
        XCTAssertEqual(embedded.count, 3 * count * MemoryLayout<Float>.size)
        let shadowIndex = Int(0.06 * Double(count - 1))
        let green = embedded.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: (count + shadowIndex) * MemoryLayout<Float>.size, as: Float.self)
        }
        XCTAssertEqual(green, corrected.channels[1][shadowIndex], accuracy: 1.0 / 65535)
    }

    @MainActor
    func testShadowCorrectionRestoresBaseAfterNeighborOrWhiteDrift() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        for driftLevel in [0.08, 1] {
            var active = base
            let result = try await MonitorShadowCalibration.refine(
                base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
                read: { rgb in
                    let xyz = self.shadowReading(rgb, table: active)
                    return rgb == SIMD3(repeating: driftLevel) && active.channels != base.channels
                        ? xyz * SIMD3(0.93, 1, 0.92) : xyz
                },
                apply: { active = $0 }, progress: { _ in }
            )

            XCTAssertNil(result.table)
            XCTAssertEqual(active.channels, base.channels)
            XCTAssertEqual(result.report.outcome, driftLevel == 1 ? .whiteCheckFailed : .neighborCheckFailed)
            XCTAssertEqual(result.report.failedNeighbor, driftLevel == 1 ? nil : 0.08)
        }
    }

    @MainActor
    func testShadowCorrectionSkipsOutOfRangeGrayAndRestoresOnCancellation() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        var writes = 0
        let dark = try await MonitorShadowCalibration.refine(
            base: base, targetY: 0.15, minimumY: 0.2,
            read: { self.shadowReading($0, table: base) * 0.5 },
            apply: { _ in writes += 1 }, progress: { _ in }
        )
        XCTAssertEqual(dark.report.outcome, .belowMeterRange)
        XCTAssertNil(dark.report.baselineError)
        XCTAssertEqual(writes, 0)

        var active = base
        do {
            _ = try await MonitorShadowCalibration.refine(
                base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2,
                read: {
                    guard active.channels == base.channels else { throw CancellationError() }
                    return self.shadowReading($0, table: active)
                },
                apply: { active = $0; writes += 1 }, progress: { _ in }
            )
            XCTFail("Expected the interrupted measurement to throw")
        } catch is CancellationError {
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(active.channels, base.channels)
        }
    }

    @MainActor
    func testInstalledCheckReservesTimeForAllCorrectionAttempts() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        let targetY = 120 * pow(0.06, 2.2)
        var active = base
        var reads = 0
        func read(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
            reads += 1
            return shadowReading(rgb, table: active)
        }
        let trial = try await MonitorShadowCalibration.refine(
            base: base, targetY: targetY, minimumY: 0.2, phase: .installedD65,
            read: read, apply: { active = $0 }, progress: { _ in })
        XCTAssertEqual(trial.report.outcome, .applied)
        let verified = try await MonitorShadowCalibration.verifyInstalledD65(
            trial.report, targetY: targetY, minimumY: 0.2, read: read)
        XCTAssertTrue(verified.passed)
        XCTAssertEqual(reads, 55)
        XCTAssertEqual(MonitorShadowCalibration.maximumInstalledReadings, 70)
        let slow = DirectPatchProtocol(area: .quarter, delay: .minute)
        XCTAssertGreaterThanOrEqual(slow.delay.duration * reads, NativeI1Pro3Plus.calibrationLifetime)
        XCTAssertNotNil(slow.installedVerificationWarning)
        XCTAssertNil(DirectPatchProtocol.automatic(displayName: "Studio Display XDR").installedVerificationWarning)
        XCTAssertNil(DirectPatchProtocol.legacy.installedVerificationWarning)
    }

    @MainActor
    func testInstalledShadowRequiresIndependentGrayAndD65Checks() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        let targetY = 120 * pow(0.06, 2.2)
        var active = base
        let trial = try await MonitorShadowCalibration.refine(
            base: base, targetY: targetY, minimumY: 0.2, phase: .installedD65,
            read: { self.shadowReading($0, table: active) },
            apply: { active = $0 }, progress: { _ in }
        )
        XCTAssertEqual(trial.report.outcome, .applied)
        XCTAssertEqual(trial.report.baseline.filter { $0.rgb == SIMD3(repeating: 0.06) }.count, 6)
        XCTAssertNotNil(trial.table)

        let verified = try await MonitorShadowCalibration.verifyInstalledD65(
            trial.report, targetY: targetY, minimumY: 0.2,
            read: { self.shadowReading($0, table: active) }
        )
        XCTAssertTrue(verified.passed)
        XCTAssertEqual(verified.readings.filter { $0.rgb == SIMD3(repeating: 0.06) }.count, 7)
        XCTAssertEqual(verified.readings.filter { $0.rgb == SIMD3(repeating: 1) }.count, 3)
        XCTAssertLessThan(try XCTUnwrap(verified.d65Error), 0.00075)

        let unchangedGray = try await MonitorShadowCalibration.verifyInstalledD65(
            trial.report, targetY: targetY, minimumY: 0.2,
            read: { self.shadowReading($0, table: base) }
        )
        XCTAssertFalse(unchangedGray.passed)

        let shiftedWhite = try await MonitorShadowCalibration.verifyInstalledD65(
            trial.report, targetY: targetY, minimumY: 0.2,
            read: { rgb in
                let xyz = self.shadowReading(rgb, table: active)
                return rgb == SIMD3(repeating: 1) ? xyz * SIMD3(0.97, 1, 1) : xyz
            }
        )
        XCTAssertFalse(shiftedWhite.passed)
        XCTAssertGreaterThan(try XCTUnwrap(shiftedWhite.whiteShift), 0.00075)
    }

    @MainActor
    func testInstalledShadowAccountsForMeasuredLuminanceVariation() async throws {
        // Replay the borderline XDR readings that motivated the uncertainty allowance.
        let targetY = 0.245623837988529
        let baselineWhite = SIMD3(113.838223420, 119.604685020, 130.793021116)
        let baseline = MonitorPatchReading(rgb: SIMD3(repeating: 1), xyz: baselineWhite)
        let trial = MonitorShadowCalibration.Report(outcome: .applied, baseline: [baseline], candidate: [],
                                                     baselineError: 0.009910187837630506, candidateError: nil,
                                                     whiteShift: nil, failedNeighbor: nil)
        let installedWhite = SIMD3(113.632176907, 119.423872829, 130.750343294)
        let readings: [SIMD3<Double>] = [
            SIMD3(0.283488974, 0.293184425, 0.338403426),
            SIMD3(0.264691742, 0.276854257, 0.323539125),
            SIMD3(0.269129510, 0.283401447, 0.324325071),
            SIMD3(0.281111886, 0.294410477, 0.343953625),
            SIMD3(0.268764902, 0.281354458, 0.335492552),
            SIMD3(0.280905768, 0.290714244, 0.345060049),
            SIMD3(0.264855890, 0.280460851, 0.324174968)
        ]
        let mean = readings.reduce(.zero, +) / Double(readings.count)
        XCTAssertGreaterThan(mean.y - targetY, 0.04)

        func verify(_ readings: [SIMD3<Double>]) async throws -> MonitorShadowCalibration.InstalledCheck {
            var index = 0
            return try await MonitorShadowCalibration.verifyInstalledD65(trial, targetY: targetY, minimumY: 0.2) { rgb in
                guard rgb == SIMD3(repeating: 0.06) else { return installedWhite }
                defer { index += 1 }
                return readings[index]
            }
        }

        let observed = try await verify(readings)
        XCTAssertTrue(observed.passed)
        XCTAssertGreaterThan(try XCTUnwrap(observed.luminanceAllowance), mean.y - targetY - 0.04)

        let repeatableMiss = try await verify(Array(repeating: mean, count: readings.count))
        XCTAssertFalse(repeatableMiss.passed)
        XCTAssertEqual(try XCTUnwrap(repeatableMiss.luminanceAllowance), 0, accuracy: 1e-10)

        let noisyMiss = try await verify(readings.enumerated().map { index, xyz in
            xyz * (1.2 + (index.isMultiple(of: 2) ? 0.2 : -0.2))
        })
        XCTAssertFalse(noisyMiss.passed)
        XCTAssertEqual(try XCTUnwrap(noisyMiss.luminanceAllowance), 0.01, accuracy: 1e-10)
    }

    @MainActor
    func testInstalledShadowLeavesAnOffTargetWhiteAlone() async throws {
        let base = try MonitorGammaTable.identity(count: 1024)
        var writes = 0
        let result = try await MonitorShadowCalibration.refine(
            base: base, targetY: 120 * pow(0.06, 2.2), minimumY: 0.2, phase: .installedD65,
            read: { self.shadowReading($0, table: base) * SIMD3(0.97, 1, 1) },
            apply: { _ in writes += 1 }, progress: { _ in }
        )
        XCTAssertEqual(result.report.outcome, .whiteCheckFailed)
        XCTAssertNil(result.table)
        XCTAssertEqual(writes, 0)
    }

    private func shadowReading(_ rgb: SIMD3<Double>, table: MonitorGammaTable) -> SIMD3<Double> {
        var drive = SIMD3<Double>.zero
        for channel in 0..<3 {
            let position = rgb[channel] * Double(table.count - 1)
            let lower = min(table.count - 2, Int(position))
            let curve = table.channels[channel]
            drive[channel] = Double(curve[lower]) + (position - Double(lower)) * Double(curve[lower + 1] - curve[lower])
        }
        drive.y += 0.008 * max(0, 1 - pow((drive.y - 0.06) / 0.02, 2))
        return 1.2 * (primaries * SIMD3(pow(drive.x, 2.2), pow(drive.y, 2.2), pow(drive.z, 2.2)))
    }

    func testRejectsIncompleteChartsAndMalformedSavedGammaTables() throws {
        let white = SIMD3<Double>(repeating: 1)
        XCTAssertThrowsError(try MonitorCharacterization(readings: [MonitorPatchReading(rgb: white, xyz: measured(white))]))
        XCTAssertThrowsError(try JSONDecoder().decode(MonitorGammaTable.self, from: Data(#"{"channels":[[]]}"#.utf8)))
    }
}

extension NativeMonitorWorkflowTests {
    func testEngineeringSerializedDirectory() throws {
        let model = try MonitorCharacterization(readings: MonitorCharacterization.chart.map {
            MonitorPatchReading(rgb: $0, xyz: measured($0))
        })
        let data = try NativeMonitorProfile.make(name: "Fixture 白", display: model,
                                                calibration: .identity(count: 256))
        func word(_ p: Int) -> Int {
            data[p..<(p+4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        XCTAssertEqual(word(0), data.count)
        XCTAssertEqual(word(8), 0x04300000)
        XCTAssertEqual(word(36), 0x61637370)
        XCTAssertEqual(word(128),12)
        for i in 0..<word(128) {
            let offset = word(136 + 12*i)
            let length = word(140 + 12*i)
            XCTAssertEqual(offset % 4,0)
            XCTAssertGreaterThanOrEqual(offset,132 + 12*word(128))
            XCTAssertLessThanOrEqual(offset + length, data.count)
        }
        print("ICC bytes=\(data.count) tags=\(word(128))")
    }

    func testEngineeringBoundariesAndLifetime() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appendingPathComponent("observer.csv")
        let body = Data("380,1,1,1\n390,1,1,1\n400,1,1,1\n410,1,1,1\n#".utf8)
        let limit = body + Data(repeating: 32, count: 1_048_576 - body.count)
        try limit.write(to:csv)
        XCTAssertEqual(try ObserverFile.importFile(csv, directory:dir).bands,4)
        try (limit + Data([32])).write(to:csv)
        XCTAssertThrowsError(try ObserverFile.importFile(csv,directory:dir))
        XCTAssertThrowsError(try I1ProfilerDisplayReference(data:Data(repeating:32,count:16_777_217)))
        XCTAssertNoThrow(try MonitorGammaTable.identity(count:65_535))
        XCTAssertThrowsError(try MonitorGammaTable.identity(count:65_536))
        let bytes = [UInt8](repeating:0,count:268)
        let invalid = Data("<CxF>".utf8)
        let gamma = Data(#"{"channels":[[0,1],[0,1],[0,1]]}"#.utf8)
        let truncated = Data(gamma.dropLast())
        func resident() throws -> UInt64 {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:info) / MemoryLayout<integer_t>.size)
            let code = withUnsafeMutablePointer(to:&info) { p in
                p.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
                    task_info(mach_task_self_,task_flavor_t(MACH_TASK_BASIC_INFO),$0,&count)
                }
            }
            guard code == KERN_SUCCESS else { throw CocoaError(.fileReadUnknown) }
            return info.resident_size
        }
        var accepted = 0
        for n in 0..<6 {
            try autoreleasepool {
                for _ in 0..<1000 {
                    accepted += try NativeI1Pro3Plus.decodeSensorFrame(bytes,offset:0).count == 129 ? 1 : 0
                    accepted += try JSONDecoder().decode(MonitorGammaTable.self,from:gamma).count == 2 ? 1 : 0
                    if (try? JSONDecoder().decode(MonitorGammaTable.self,from:truncated)) != nil { XCTFail("Truncated JSON accepted") }
                    if (try? I1ProfilerDisplayReference(data:invalid)) != nil { XCTFail("Truncated XML accepted") }
                }
            }
            print("LIFETIME cycles=\((n+1)*1000) resident_bytes=\(try resident())")
        }
        XCTAssertEqual(accepted,12000)
    }
}
