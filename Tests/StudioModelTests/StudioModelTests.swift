import XCTest
import Foundation
import ArgyllCore
@testable import ArgyllStudio

final class StudioModelTests: XCTestCase {
    private var correctionSpectra: String {
        """
        CCSS
        DESCRIPTOR "Synthetic workflow fixture"
        SPECTRAL_BANDS "4"
        SPECTRAL_START_NM "380"
        SPECTRAL_END_NM "410"
        SPECTRAL_NORM "100"
        NUMBER_OF_FIELDS 5
        BEGIN_DATA_FORMAT
        SAMPLE_ID SPEC_380 SPEC_390 SPEC_400 SPEC_410
        END_DATA_FORMAT
        NUMBER_OF_SETS 1
        BEGIN_DATA
        1 10.0 20.0 30.0 40.0
        END_DATA
        """
    }

    @MainActor
    func testCorrectionFromFilesCopiesInputsValidatesOutputAndRequiresExplicitApplication() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let reference = fixture.root.appendingPathComponent("reference, measurements.ti3")
        try "measurement fixture".write(to: reference, atomically: true, encoding: .utf8)
        fixture.model.available = [.ccxxmake]
        fixture.model.correctionSettings.source = .files
        fixture.model.correctionSettings.referenceFile = reference.path
        fixture.model.correctionSettings.name = "My correction"
        try fixture.executable("ccxxmake", "import sys,pathlib\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nassert pathlib.Path('reference.ti3').read_text()=='measurement fixture'\npathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: correctionSpectra)))")
        XCTAssertTrue(fixture.model.canStartCorrection)
        fixture.model.startCorrection()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete"); XCTAssertNil(fixture.model.error)
        XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccss)
        XCTAssertTrue(fixture.model.log.contains("-f|reference.ti3"))
        XCTAssertTrue(fixture.model.settings.correction.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.model.currentDirectory!.appendingPathComponent("commands.txt").path))
        fixture.model.useInspectedCorrection()
        XCTAssertEqual(fixture.model.settings.correction, fixture.model.inspectedCorrectionURL?.path)
        let restored = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restored.correctionDocument?.kind, .ccss)
        XCTAssertEqual(restored.correctionSettings.name, "My correction")
    }

    @MainActor
    func testMissingOrInvalidCorrectionOutputNeverReportsSuccess() async throws {
        for content in [Optional<String>.none, "CCSS\n"] {
            let fixture = try fixture(); defer { fixture.cleanup() }
            fixture.model.available = [.ccxxmake]
            let script = content.map { "import pathlib,sys\npathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: $0)))" } ?? "pass"
            try fixture.executable("ccxxmake", script)
            fixture.model.startCorrection()
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Failed")
            XCTAssertNotNil(fixture.model.error); XCTAssertNil(fixture.model.correctionDocument)
            XCTAssertFalse(fixture.model.correctionSession)
        }
    }

    @MainActor
    func testCorrectionMenuButtonsDoNotSendChoicesDuringCalibrationPrompts() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.available = [.ccxxmake]
        let script = """
        import os,sys,tty,pathlib
        tty.setraw(0)
        def menu(ready):
            print('Press 1 .. 4:',flush=True)
            print('1) Select an instrument',flush=True)
            print('2) Measure test patches',flush=True)
            print('3) Save Colorimeter Calibration Spectral Set' if ready else '3) [ Save Colorimeter Calibration Spectral Set ]',flush=True)
            print('4) Exit',flush=True)
        menu(False)
        assert os.read(0,1)==b'2'
        print('Place on the reflective white reference, then hit any key to continue:',flush=True)
        assert os.read(0,1)==b' '
        menu(True)
        assert os.read(0,1)==b'3'
        pathlib.Path(sys.argv[-1]).write_text(\(String(reflecting: correctionSpectra)))
        print('Fixture saved',flush=True)
        menu(True)
        assert os.read(0,1)==b'4'
        """
        try fixture.executable("ccxxmake", script)
        fixture.model.startCorrection()
        try await waitUntil { fixture.model.correctionMenuReady }
        XCTAssertFalse(fixture.model.correctionCanSave)
        fixture.model.sendCorrectionChoice(3) // Not enabled until reference readings exist.
        fixture.model.sendCorrectionChoice(2)
        try await waitUntil { fixture.model.log.contains("reflective white reference") && fixture.model.waitingForInput }
        XCTAssertFalse(fixture.model.correctionMenuReady)
        fixture.model.sendCorrectionChoice(3) // Must not consume the tile prompt's key.
        fixture.model.send(" ")
        try await waitUntil { fixture.model.correctionMenuReady && fixture.model.correctionCanSave }
        fixture.model.sendCorrectionChoice(3)
        try await waitUntil { fixture.model.log.contains("Fixture saved") && fixture.model.correctionMenuReady }
        fixture.model.sendCorrectionChoice(4)
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertEqual(fixture.model.correctionDocument?.kind, .ccss)
    }

    @MainActor
    func testCustomObserverImportPersistsAndReportKeepsTheObserverUsedAtStart() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        // Synthetic data tests the import/command path; it is not Apple CMF data.
        let source = fixture.root.appendingPathComponent("Generic fixture.csv")
        try "wavelength_nm,x_bar,y_bar,z_bar\n380,0.1,0.2,0.3\n390,0.2,0.3,0.4\n400,0.3,0.4,0.5\n410,0.2,0.1,0.3\n".write(to: source, atomically: true, encoding: .utf8)
        fixture.model.measurementMode = .native
        fixture.model.available = [.dispcal]
        fixture.model.settings.observer = ObserverFile.appleSelection
        XCTAssertFalse(fixture.model.canStartMeasurement)
        XCTAssertNotNil(fixture.model.measurementPreviewError)
        try fixture.model.importObserver(source, apple: true, directory: fixture.root.appendingPathComponent("Imported observers"))
        let file = try XCTUnwrap(fixture.model.settings.appleObserver)
        try FileManager.default.removeItem(at: source)
        XCTAssertTrue(fixture.model.canStartMeasurement)
        let restored = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(restored.settings.appleObserver, file)
        XCTAssertEqual(restored.settings.observer, ObserverFile.appleSelection)
        try fixture.executable("dispcal", "import sys,time\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\ntime.sleep(0.1)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        fixture.model.settings.observer = "1931_2"
        try await waitUntil { !fixture.model.running }
        let reading = try XCTUnwrap(fixture.model.latestReading)
        XCTAssertEqual(reading.observer, ObserverFile.appleSelection)
        XCTAssertEqual(reading.observerSHA256, file.sha256)
        XCTAssertTrue(fixture.model.log.contains("-Q|\(file.path)"))
        XCTAssertTrue(fixture.model.completeSessionLog.contains(file.sha256))
    }

    @MainActor
    private func fixture() throws -> Fixture { try Fixture() }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), "Timed out waiting for the session state")
    }

    private var displayReport: String {
        """
        Uncalibrated response:
        Black level = 0.1200 cd/m^2
        50%   level = 26.40 cd/m^2
        White level = 123.45 cd/m^2
        Aprox. gamma = 2.20
        Contrast ratio = 1029:1
        White chromaticity coordinates 0.3127, 0.3290
        White    Correlated Color Temperature = 6504K, DE 2K to locus = 0.1
        White Correlated Daylight Temperature = 6500K, DE 2K to locus = 0.1
        """
    }

    @MainActor
    func testNativeMonitorReportIsDefaultAndRunsDispcalWithoutSpotreadOrExtraPatch() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        XCTAssertEqual(StudioModel(defaults: fixture.defaults).measurementMode, .native)
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "import sys\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
        XCTAssertTrue(fixture.model.log.contains("ARGS:-R|-v"))
        XCTAssertFalse(fixture.model.log.contains("spotread"))
        XCTAssertFalse(fixture.model.log.contains("[white patch]"))
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
        XCTAssertEqual(fixture.model.latestReading?.cct, 6504)
        XCTAssertEqual(fixture.model.readings.count, 1)
        XCTAssertEqual(fixture.model.readings.first?.method, "Native display · -R")
    }

    @MainActor
    func testCurrentCalibrationMonitorReportUsesLowercaseR() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .calibrated
        try fixture.executable("dispcal", "import sys\nprint('ARGS:'+'|'.join(sys.argv[1:]),flush=True)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertTrue(fixture.model.log.contains("ARGS:-r|-v"))
        XCTAssertEqual(fixture.model.latestReading?.method, "Current calibration · -r")
        XCTAssertEqual(fixture.model.status, "Complete")
    }

    @MainActor
    func testClearOutputDuringAReportPreservesCommandParsingAndTheCompleteLog() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "import os,tty\ntty.setraw(0)\nprint('before-clear\\nHit any key to continue:',flush=True)\nos.read(0,1)\nprint(\(String(reflecting: displayReport)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { fixture.model.waitingForInput }
        fixture.model.clearOutput()
        XCTAssertTrue(fixture.model.log.isEmpty)
        XCTAssertTrue(fixture.model.running)
        fixture.model.send("a")
        try await waitUntil { !fixture.model.running }
        XCTAssertFalse(fixture.model.log.contains("before-clear"))
        XCTAssertTrue(fixture.model.completeSessionLog.contains("before-clear"))
        XCTAssertTrue(fixture.model.completeSessionLog.contains("White level = 123.45"))
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
        fixture.model.clearOutput()
        XCTAssertEqual(fixture.model.readings.count, 1)
    }

    @MainActor
    func testIncompleteMonitorReportCannotBecomeASuccessfulReading() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        try fixture.executable("dispcal", "print('White level = 123.45 cd/m^2',flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.readings.isEmpty)
        XCTAssertTrue(fixture.model.error?.contains("complete monitor report") == true)
    }

    @MainActor
    func testNativeBypassWarningIsPreservedInReadoutAndReadingProvenance() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        fixture.model.measurementMode = .native
        let output = "Warning: Unable to access to VideoLUTs so can't be sure colors are native\n" + displayReport
        try fixture.executable("dispcal", "print(\(String(reflecting: output)),flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNotNil(fixture.model.whiteReadoutNotice)
        XCTAssertEqual(fixture.model.latestReading?.method, "Native requested · bypass unconfirmed")
        XCTAssertEqual(fixture.model.latestReading?.luminance, 123.45)
    }

    @MainActor
    func testExplicitHelpRequestIsNotReportedAsACommandFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("iccdump", "import sys\nprint('Diagnostic: Usage requested',flush=True)\nsys.exit(1)")
        fixture.model.expertTool = .iccdump
        fixture.model.expertArguments = "-?"
        fixture.model.expertDirectory = fixture.root.path
        fixture.model.runExpert()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
    }

    @MainActor
    func testInvalidArgumentsBeforeAHelpFlagStillReportFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("iccdump", "import sys\nprint('Diagnostic: Flag -Z not recognised',flush=True)\nsys.exit(1)")
        fixture.model.expertTool = .iccdump
        fixture.model.expertArguments = "-Z -?"
        fixture.model.expertDirectory = fixture.root.path
        fixture.model.runExpert()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertNotNil(fixture.model.error)
    }

    @MainActor
    func testRelativeAndAmbientReadingsStayInConsoleAndOutOfAbsoluteHistory() async throws {
        for mode in ["-eb", "-a", "-ew"] {
            let fixture = try fixture(); defer { fixture.cleanup() }
            try fixture.executable("spotread", "print('Result is XYZ: 95.05 100 108.88, Yxy: 100 0.31271 0.32902',flush=True)")
            fixture.model.showWhitePatch = false
            fixture.model.whiteExtra = mode
            fixture.model.startWhiteMeasurement()
            try await waitUntil { !fixture.model.running }
            XCTAssertEqual(fixture.model.status, "Complete")
            XCTAssertNil(fixture.model.latestReading)
            XCTAssertTrue(fixture.model.readings.isEmpty)
            XCTAssertNotNil(fixture.model.whiteReadoutNotice)
            XCTAssertTrue(fixture.model.log.contains("Yxy: 100"))
        }
    }

    @MainActor
    func testAbsoluteMeasurementStillCreatesAReading() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "print('Result is XYZ: 114.2 120.8 131.5, Yxy: 120.8 0.31271 0.32902\\nCCT = 6504K',flush=True)")
        fixture.model.showWhitePatch = false
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertNil(fixture.model.whiteReadoutNotice)
        XCTAssertEqual(fixture.model.latestReading?.luminance, 120.8)
        XCTAssertEqual(fixture.model.readings.count, 1)
    }

    @MainActor
    func testWhitePatchFailureStopsAndReapsMeasurementProcess() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\nprint('Waiting for instrument',flush=True)\ntime.sleep(30)")
        try fixture.executable("dispwin", "import sys\nprint('Error: invalid display number',flush=True)\nsys.exit(1)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertFalse(fixture.model.whiteSession)
        XCTAssertTrue(fixture.model.error?.contains("white patch closed") == true)
        XCTAssertTrue(fixture.model.log.contains("spotread exited with status"))
    }

    @MainActor
    func testMissingWhitePatchExecutableFailsTheSession() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("Executable not found") == true)
    }

    @MainActor
    func testUnexpectedCleanWhitePatchExitAlsoStopsMeasurement() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        try fixture.executable("dispwin", "print('Patch closed',flush=True)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("exit 0") == true)
    }

    @MainActor
    func testManualPatchStartsAndUserStopDoesNotBecomeAFailure() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        let marker = fixture.root.appendingPathComponent("patch-started")
        try fixture.executable("spotread", "import time\ntime.sleep(30)")
        try fixture.executable("dispwin", "import sys,time,pathlib\nprint('Hit return to start',flush=True)\nsys.stdin.readline()\npathlib.Path(\(String(reflecting: marker.path))).write_text('started')\ntime.sleep(30)")
        fixture.model.startWhiteMeasurement()
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertTrue(fixture.model.running)
        fixture.model.stop()
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Stopped")
        XCTAssertNil(fixture.model.error)
    }

    @MainActor
    func testVerificationMismatchFailsEvenWithZeroExitStatus() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("dispwin", "import sys,time\nsys.stdout.write(\"Verify: 'external.icc' is NOT \" );sys.stdout.flush()\ntime.sleep(0.05)\nprint('loaded (discrepancy 12.0%)',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("Verification failed") == true)
        XCTAssertNil(fixture.model.notice)
    }

    @MainActor
    func testVerificationMatchReportsSuccessAndMissingResultFails() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.executable("dispwin", "print(\"Verify: 'external.icc' IS loaded (discrepancy 0.0%)\",flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Complete")
        XCTAssertNil(fixture.model.error)
        XCTAssertTrue(fixture.model.notice?.contains("Verification passed") == true)
        try fixture.executable("dispwin", "print('No verification result',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "verify")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.status, "Failed")
        XCTAssertTrue(fixture.model.error?.contains("could not be confirmed") == true)
        XCTAssertNil(fixture.model.notice)
    }

    @MainActor
    func testExternalProfileSurvivesAnActionAndARelaunch() async throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.model.addProfile(fixture.externalProfile)
        try fixture.executable("dispwin", "print('Calibration set',flush=True)")
        fixture.model.runProfile(fixture.externalProfile, action: "load")
        try await waitUntil { !fixture.model.running }
        XCTAssertEqual(fixture.model.profiles.map(\.url), [fixture.externalProfile])
        let reopened = StudioModel(defaults: fixture.defaults)
        XCTAssertEqual(reopened.profiles.map(\.url), [fixture.externalProfile])
    }

    @MainActor
    func testRefreshDeduplicatesImportsAndKeepsThemWithMissingOutputFolder() throws {
        let fixture = try fixture(); defer { fixture.cleanup() }
        try fixture.model.addProfile(fixture.externalProfile)
        fixture.model.refreshProfiles()
        XCTAssertEqual(fixture.model.profiles.count, 1)
        let profile = fixture.output.appendingPathComponent("nested.icc")
        try FileManager.default.createDirectory(at: fixture.output, withIntermediateDirectories: true)
        try Data().write(to: profile)
        try fixture.model.addProfile(profile)
        try fixture.model.addProfile(profile)
        fixture.model.refreshProfiles()
        XCTAssertEqual(fixture.model.profiles.count, 2)
        XCTAssertEqual(Set(fixture.model.profiles.map(\.url)).count, 2)
        try FileManager.default.removeItem(at: profile)
        fixture.model.refreshProfiles()
        XCTAssertEqual(fixture.model.profiles.map(\.url), [fixture.externalProfile])
    }
}

@MainActor
private final class Fixture {
    let root: URL
    let output: URL
    let externalProfile: URL
    let defaults: UserDefaults
    let model: StudioModel
    private let suite = "ArgyllStudioTests.\(UUID().uuidString)"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ArgyllStudioTests-\(UUID())")
        output = root.appendingPathComponent("sessions")
        externalProfile = root.appendingPathComponent("external.icc")
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: externalProfile)
        model = StudioModel(defaults: defaults)
        model.binaryPath = bin.path
        model.outputPath = output.path
        model.measurementMode = .spot // These fixtures exercise the explicit spot workflow.
    }

    func executable(_ name: String, _ script: String) throws {
        let url = root.appendingPathComponent("bin").appendingPathComponent(name)
        try ("#!/usr/bin/python3\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    func cleanup() {
        model.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}
