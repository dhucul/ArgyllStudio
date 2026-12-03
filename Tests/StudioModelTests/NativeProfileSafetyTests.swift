import ArgyllCore
import Foundation
import XCTest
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
        XCTAssertEqual(legacy.verificationSpectralGrid, .standard)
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
        XCTAssertEqual(saved.correctionReferenceSpectralGrid, .fine)
        XCTAssertEqual(saved.verificationSpectralGrid, .fine)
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
        XCTAssertThrowsError(try NativeProfileAssignment.validatedProfile(at: url, calibrated: false))
    }

    @MainActor
    func testRecoveryJournalRestoresOnlyItsOwnTrialInTheOriginalPreset() throws {
        let folder = URL(fileURLWithPath: "/temporary-calibration", isDirectory: true)
        let original = URL(fileURLWithPath: "/original.icc")
        let trial = folder.appendingPathComponent("trial.icc")
        let record = NativeColorSyncCalibration.Recovery(displayUUID: "XDR", slot: "1", originalURL: original,
            originalHash: "before", originalTable: try .identity(count: 256), temporaryFolder: folder, assignedTrials: [trial])
        let decoded = try JSONDecoder().decode(NativeColorSyncCalibration.Recovery.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.action(slot: "1", url: trial, activeHash: "trial"), .restore)
        XCTAssertEqual(decoded.action(slot: "2", url: trial, activeHash: "trial"), .waitForPreset)
        XCTAssertEqual(decoded.action(slot: "1", url: original, activeHash: "before"), .confirmRestored)
        XCTAssertEqual(decoded.action(slot: "1", url: URL(fileURLWithPath: "/other.icc"), activeHash: "other"), .discard)
    }
}
