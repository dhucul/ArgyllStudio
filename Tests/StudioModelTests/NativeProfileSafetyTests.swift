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
