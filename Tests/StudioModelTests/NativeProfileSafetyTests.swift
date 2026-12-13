import Foundation
import XCTest
@testable import ArgyllCore
@testable import ArgyllStudio

final class NativeProfileSafetyTests: XCTestCase {
    @MainActor
    func testCurveWritesRequireAKnownProfileAndTheMeasuredPreset() throws {
        func report(startingHash: String?) -> NativeMonitorReport {
            NativeMonitorReport(displayName: "Fixture", displayUUID: "uuid", startingProfileHash: startingHash,
                                meter: "meter", correction: nil, requested: nil, calibrationUnavailable: nil,
                                calibrated: true, targetsMet: nil, targetY: nil, white: .zero, black: .zero,
                                whiteError: nil, maximumToneError: nil, maximumProfileYError: 0,
                                meanProfileChromaticityError: nil, calibrationChart: [], profileChart: [],
                                holdout: [], shadow: nil, startingPresetID: "factory-slot:A")
        }
        let measured = report(startingHash: "before")
        XCTAssertNoThrow(try NativeProfileAssignment.validatePreset(measured, currentPreset: "factory-slot:A",
                                                                    activeHash: "installed", allowedProfileHash: "installed"))
        XCTAssertThrowsError(try NativeProfileAssignment.validatePreset(measured, currentPreset: "factory-slot:B",
                                                                        activeHash: "installed", allowedProfileHash: "installed"))
        XCTAssertThrowsError(try NativeProfileAssignment.validatePreset(measured, currentPreset: "factory-slot:A",
                                                                        activeHash: "elsewhere"))
        XCTAssertThrowsError(try NativeProfileAssignment.validatePreset(report(startingHash: nil), currentPreset: "factory-slot:A",
                                                                        activeHash: "before"))
    }

    func testOpticalVerificationUsesTheRecordedSpectrometerOrCCMXGrid() throws {
        var report = NativeMonitorReport(displayName: "Fixture", displayUUID: "uuid", startingProfileHash: nil,
                                         meter: "i1Pro3 Plus", correction: nil, requested: nil, calibrationUnavailable: nil,
                                         calibrated: true, targetsMet: nil, targetY: nil, white: .zero, black: .zero,
                                         whiteError: nil, maximumToneError: nil, maximumProfileYError: 0,
                                         meanProfileChromaticityError: nil, calibrationChart: [], profileChart: [],
                                         holdout: [], shadow: nil)
        let legacy = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(report))
        XCTAssertNil(legacy.spectralGrid)
        XCTAssertNil(legacy.verificationSlitFunctionID)
        XCTAssertFalse(legacy.canVerifyWithCurrentPatchProtocol)
        XCTAssertEqual(legacy.verificationSpectralGrid, .standard)
        XCTAssertEqual(legacy.verificationMinimumY, 0.2)
        report.spectralGrid = .fine
        let fine = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(fine.verificationSpectralGrid, .fine)

        let ccmx = try CorrectionDocument(text: """
            CCMX
            INSTRUMENT "i1Display Pro"
            REFERENCE "i1Pro3 Plus"
            KEYWORD "REFERENCE_SPECTRAL_GRID"
            REFERENCE_SPECTRAL_GRID "fine"
            NUMBER_OF_FIELDS 3
            BEGIN_DATA_FORMAT
            XYZ_X XYZ_Y XYZ_Z
            END_DATA_FORMAT
            NUMBER_OF_SETS 3
            BEGIN_DATA
            1 0 0
            0 1 0
            0 0 1
            END_DATA
            """)
        var corrected = NativeMonitorReport(displayName: "Fixture", displayUUID: "uuid", startingProfileHash: nil,
                                            meter: "i1Display Pro", correction: "Fixture.ccmx", requested: nil,
                                            calibrationUnavailable: nil, calibrated: true, targetsMet: nil, targetY: nil,
                                            white: .zero, black: .zero, whiteError: nil, maximumToneError: nil,
                                            maximumProfileYError: 0, meanProfileChromaticityError: nil,
                                            calibrationChart: [], profileChart: [], holdout: [], shadow: nil)
        XCTAssertEqual(corrected.verificationSpectralGrid, .standard)
        corrected.correctionReferenceSpectralGrid = ccmx.referenceSpectralGrid
        let saved = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(corrected))
        XCTAssertNil(saved.spectralGrid)
        XCTAssertNil(saved.correctionReferenceColorimetry)
        XCTAssertEqual(saved.correctionReferenceSpectralGrid, .fine)
        XCTAssertEqual(saved.verificationSpectralGrid, .fine)
        corrected.correctionReferenceSpectralGrid = .standard
        corrected.correctionReferenceColorimetry = .i1ProfilerModel
        let modeled = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(corrected))
        XCTAssertEqual(modeled.correctionReferenceColorimetry, .i1ProfilerModel)
        XCTAssertEqual(modeled.verificationSpectralGrid, .standard)
        report.verificationSlitFunctionID = "v1:" + String(repeating: "b", count: 64)
        report.patchProtocolID = NativePatchProtocol.identifier
        let withSlit = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(withSlit.verificationSlitFunctionID, report.verificationSlitFunctionID)
        XCTAssertTrue(withSlit.canVerifyWithCurrentPatchProtocol)
        XCTAssertEqual(withSlit.recordedPatchProtocol, .legacy)
        for area in DirectPatchProtocol.Area.allCases {
            for delay in DirectPatchProtocol.Delay.allCases {
                let recorded = DirectPatchProtocol(area: area, delay: delay)
                report.patchProtocolID = recorded.id
                let decoded = try JSONDecoder().decode(NativeMonitorReport.self, from: JSONEncoder().encode(report))
                XCTAssertEqual(decoded.recordedPatchProtocol, recorded)
                XCTAssertEqual(decoded.canVerifyWithCurrentPatchProtocol, delay != .minute)
                XCTAssertEqual(decoded.recordedPatchProtocol?.installedVerificationWarning != nil, delay == .minute)
            }
        }
        report.patchProtocolID = "LEGACY_DESKTOP"
        XCTAssertFalse(report.canVerifyWithCurrentPatchProtocol)
    }

    @MainActor
    func testOpticalVerificationAcceptsAnInRangeShadowWithLowerModeledY() async throws {
        let mode = NativeCorrelationReferenceColorimetry.i1ProfilerModel
        let spectrum = Array(repeating: 1.0, count: NativeSpectralGrid.standard.sampleCount)
        let measuredWhite = try CIE1931.reading(spectrum: spectrum)
        let measuredShadow = try CIE1931.reading(spectrum: spectrum.map { $0 * 0.205 / measuredWhite.y })
        let white = try mode.referenceReading(measuredWhite).xyz
        let shadow = try mode.referenceReading(measuredShadow)
        XCTAssertGreaterThan(shadow.photometricY, 0.2)
        XCTAssertLessThan(shadow.y, 0.2)
        let session = NativeMonitorReport(displayName: "Fixture", displayUUID: "uuid", startingProfileHash: nil,
                                          meter: "i1Display Pro", correction: "Fixture.ccmx", requested: nil,
                                          calibrationUnavailable: nil, calibrated: true, targetsMet: nil, targetY: nil,
                                          white: white, black: .zero, whiteError: nil, maximumToneError: nil,
                                          maximumProfileYError: 0, meanProfileChromaticityError: nil,
                                          calibrationChart: [], profileChart: [], holdout: [], shadow: nil,
                                          correctionReferenceColorimetry: mode)
        let base = try MonitorGammaTable.identity(count: 256)
        func read(_ rgb: SIMD3<Double>) async throws -> SIMD3<Double> {
            rgb.x == 1 ? white : shadow.xyz
        }
        let trial = try await MonitorShadowCalibration.refine(
            base: base, targetY: shadow.y, minimumY: session.verificationMinimumY, phase: .installedD65,
            d65White: white, read: read, apply: { _ in }, progress: { _ in })
        XCTAssertEqual(trial.report.outcome, .alreadyNeutral)
        let check = try await MonitorShadowCalibration.verifyInstalledD65(
            trial.report, targetY: shadow.y, minimumY: session.verificationMinimumY,
            expectedWhiteY: white.y, d65White: white, read: read)
        XCTAssertTrue(check.passed)
    }

    func testSlitProfileLookupUsesExactArchivedBytes() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.json")
        let raw = """
            {"version":1,"meterSerial":42,"offsetStepNanometers":3.3333333333333335,"lines":[
              {"wavelengthNanometers":380,"response":[0.1,0.8,0.1]},
              {"wavelengthNanometers":730,"response":[0.1,0.8,0.1]}
            ]}
            """
        try Data(raw.utf8).write(to: original)
        let profile = try SlitFunctionProfile(url: original)
        let id = profile.function.identifier
        try profile.archive(in: directory)
        try profile.archiveBesideCorrections(in: directory)
        let sessionFile = directory.appendingPathComponent("slit-function.json")
        XCTAssertEqual(SlitFunctionProfile.matching(id, in: directory, selected: nil)?.name, sessionFile.lastPathComponent)
        try Data((raw + "\n").utf8).write(to: sessionFile)
        let published = try XCTUnwrap(SlitFunctionProfile.matching(id, in: directory, selected: nil))
        XCTAssertNotEqual(published.name, sessionFile.lastPathComponent)
        XCTAssertEqual(published.function.identifier, id)
        XCTAssertNil(SlitFunctionProfile.matching("v1:" + profile.function.sha256, in: directory, selected: profile))
    }

    @MainActor
    func testProfilePreservesRestoredCurvesWhenCalibrationIsUnavailable() throws {
        let response = try MonitorCharacterization(readings: MonitorCharacterization.chart.map { rgb in
            MonitorPatchReading(rgb: rgb, xyz: SIMD3(40, 20, 1) * rgb.x + SIMD3(35, 70, 12) * rgb.y + SIMD3(18, 7, 95) * rgb.z)
        })
        let linear = try MonitorGammaTable.identity(count: 256)
        let original = try linear.scaled(by: 0.8)
        let calibrated = try linear.scaled(by: 0.9)
        func embedded(_ table: MonitorGammaTable?, bypass: MonitorGammaTable? = nil,
                      starting: MonitorGammaTable?) throws -> MonitorGammaTable? {
            let data = try NativeMonitorWorkflow.makeProfile(name: "Curve selection", display: response,
                                                             calibrated: table, bypass: bypass, original: starting)
            return try NativeProfileAssignment.transferTable(in: data, formulaSampleCount: linear.count)
        }

        // Fallback and profile-only runs both measure with the original curves.
        XCTAssertTrue(try XCTUnwrap(embedded(nil, starting: original)).matches(original))
        XCTAssertTrue(try XCTUnwrap(embedded(calibrated, starting: original)).matches(calibrated))
        XCTAssertTrue(try XCTUnwrap(embedded(nil, bypass: linear, starting: original)).matches(linear))
        XCTAssertNil(try embedded(nil, starting: nil))
    }

    @MainActor
    func testICCPreflightRejectsAColorSyncValidProfileWithZeroWhite() throws {
        let readings = MonitorCharacterization.chart.map { rgb in
            MonitorPatchReading(rgb: rgb, xyz: SIMD3(40, 20, 1) * rgb.x + SIMD3(35, 70, 12) * rgb.y + SIMD3(18, 7, 95) * rgb.z)
        }
        let model = try MonitorCharacterization(readings: readings)
        let blackout = try MonitorGammaTable(channels: [[0, 0], [0, 0], [0, 0]])
        let data = try NativeMonitorProfile.make(name: "Offline preflight", display: model, calibration: blackout)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("icc")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        XCTAssertThrowsError(try NativeProfileAssignment.validatedProfile(at: url, calibrated: false, formulaSampleCount: blackout.count))
    }

    @MainActor
    func testRecoveryJournalRestoresOnlyItsOwnTrialInTheOriginalPreset() throws {
        let folder = URL(fileURLWithPath: "/temporary-calibration", isDirectory: true)
        let original = URL(fileURLWithPath: "/original.icc")
        let trial = folder.appendingPathComponent("trial.icc")
        let record = NativeColorSyncCalibration.Recovery(displayUUID: "XDR", slot: "1", originalURL: original,
            originalHash: "before", originalTable: try .identity(count: 256), temporaryFolder: folder, assignedTrials: [trial])
        let decoded = try JSONDecoder().decode(NativeColorSyncCalibration.Recovery.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.action(slot: "1", url: trial), .restore)
        XCTAssertEqual(decoded.action(slot: "2", url: trial), .waitForPreset)
        // The assignment can already be original while the active profile still shows a trial.
        XCTAssertEqual(decoded.action(slot: "1", url: original), .confirmRestored)
        let factory = NativeColorSyncCalibration.Recovery(displayUUID: "XDR", slot: "1", originalURL: nil,
            originalHash: "factory", originalTable: decoded.originalTable, temporaryFolder: folder, assignedTrials: [trial])
        XCTAssertEqual(factory.action(slot: "1", url: nil), .confirmRestored)
        XCTAssertEqual(factory.action(slot: "2", url: nil), .waitForPreset)
        XCTAssertEqual(decoded.action(slot: "1", url: URL(fileURLWithPath: "/other.icc")), .discard)
    }
}
