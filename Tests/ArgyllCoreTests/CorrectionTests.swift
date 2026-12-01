import XCTest
@testable import ArgyllCore

final class CorrectionTests: XCTestCase {
    private let matrix = """
    CCMX
    DESCRIPTOR "Fixture matrix"
    INSTRUMENT "Fixture colorimeter"
    DISPLAY "Fixture display"
    KEYWORD "TECHNOLOGY"
    TECHNOLOGY "LCD"
    NUMBER_OF_FIELDS 3
    BEGIN_DATA_FORMAT
    XYZ_X XYZ_Y XYZ_Z
    END_DATA_FORMAT
    NUMBER_OF_SETS 3
    BEGIN_DATA
    1.0 0.0 0.0
    0.0 1.0 0.0
    0.0 0.0 1.0
    END_DATA
    """
    private let spectral = """
    CCSS
    DESCRIPTOR "Fixture spectra"
    KEYWORD "SPECTRAL_BANDS"
    SPECTRAL_BANDS "4"
    SPECTRAL_START_NM "380"
    SPECTRAL_END_NM "410"
    SPECTRAL_NORM "100"
    NUMBER_OF_FIELDS 5
    BEGIN_DATA_FORMAT
    SAMPLE_ID SPEC_380 SPEC_390 SPEC_400 SPEC_410
    END_DATA_FORMAT
    NUMBER_OF_SETS 2
    BEGIN_DATA
    1 10.0 20.0 30.0 40.0
    2 40.0 30.0 20.0 10.0
    END_DATA
    """

    func testNativeWhitePointUsesCorrectedXYZAndReportsTheFile() throws {
        let document = try CorrectionDocument(text: matrix.replacingOccurrences(of: "1.0 0.0 0.0", with: "1.0 0.1 0.0")
            .replacingOccurrences(of: "0.0 1.0 0.0", with: "0.0 1.1 0.0"))
        let raw = NativeMeterReading(x: 80, y: 100, z: 110, spectrum: [], minimumChromaticityLuminance: 0)
        let corrected = try document.correctedReading(raw)
        var result = WhiteReading(native: corrected, instrument: "i1Display Pro")
        result.correctionPath = "/test/display.ccmx"
        XCTAssertEqual(result.luminance, 110, accuracy: 1e-12)
        XCTAssertEqual(result.x, 90.0 / 310.0, accuracy: 1e-12)
        XCTAssertEqual(result.y, 110.0 / 310.0, accuracy: 1e-12)
        XCTAssertEqual(result.correctionDescription, "CCMX applied · display.ccmx")
        XCTAssertThrowsError(try CorrectionDocument(text: spectral).correctedReading(raw))
    }

    func testNativeCCMXObserverCompatibilityChecksTagsAndLegacyNames() throws {
        func document(_ instrument: String, _ observer: String? = nil) throws -> CorrectionDocument {
            let text = matrix.replacingOccurrences(of: "INSTRUMENT \"Fixture colorimeter\"",
                with: "INSTRUMENT \"\(instrument)\"" + (observer.map { "\nOBSERVER \"\($0)\"" } ?? ""))
            return try CorrectionDocument(text: text)
        }
        XCTAssertEqual(try document("i1Display Pro").nativeObserverCompatibility, .unspecified)
        XCTAssertEqual(try document("i1Display Pro", "1931_2").nativeObserverCompatibility, .standard)
        XCTAssertEqual(try document("i1Display Pro", "custom").nativeObserverCompatibility, .other)
        XCTAssertEqual(try document("i1Display Pro (CIE 1931 2 degree observer)").nativeObserverCompatibility, .standard)
        XCTAssertEqual(try document("i1Display Pro (CIE 1964 10 degree observer)").nativeObserverCompatibility, .other)
        XCTAssertEqual(try document("i1Display Pro (Custom observer)", "1931_2").nativeObserverCompatibility, .other)
    }

    func testCorrectionMarkerAppearsOnlyAtActiveScreenPlacementPrompts() {
        let continuePrompt = "Hit Esc or Q to give up, any other key to continue:"
        let placement = "Place instrument on test window.\r\n" + continuePrompt
        XCTAssertTrue(CorrectionMenu.awaitsScreenPlacement(in: placement))
        XCTAssertTrue(CorrectionMenu.awaitsScreenPlacement(in: "Place instrument back on test window.\n" + continuePrompt))
        XCTAssertTrue(CorrectionMenu.awaitsScreenPlacement(in:
            "Calibration: Place instrument on test window.\n Hit any key to continue,\n or hit Esc or Q to abort:"))
        XCTAssertFalse(CorrectionMenu.awaitsScreenPlacement(in: "Place instrument on test window."))
        XCTAssertFalse(CorrectionMenu.awaitsScreenPlacement(in: "Place instrument on its reflective white reference.\n" + continuePrompt))
        XCTAssertFalse(CorrectionMenu.awaitsScreenPlacement(in: placement + "\r\nPatch 1 of 19"))
    }

    func testCCSSUsesItsOwnFlagsAndDoesNotNeedAnObserverFile() throws {
        var common = CalibrationSettings(); common.observer = ObserverFile.appleSelection; common.videoRange = true
        let settings = CorrectionSettings()
        let command = try settings.command(display: 2, instrument: 3, observer: common)
        XCTAssertEqual(command.tool, .ccxxmake)
        XCTAssertTrue(command.arguments.contains("-S")); XCTAssertTrue(command.arguments.contains("-d2")); XCTAssertTrue(command.arguments.contains("-c3"))
        XCTAssertEqual(command.arguments[command.arguments.firstIndex(of: "-E")! + 1], "Display correction")
        XCTAssertEqual(command.arguments[command.arguments.firstIndex(of: "-t")! + 1], "l")
        XCTAssertFalse(command.arguments.contains("-o")); XCTAssertFalse(command.arguments.contains("-Q")); XCTAssertFalse(command.arguments.contains("-b120"))
        XCTAssertEqual(command.expectedFiles, ["display-correction.ccss"])
    }

    func testCCMXUsesColorimeterModeAndCorrectObserverArgument() throws {
        var settings = CorrectionSettings(); settings.kind = .ccmx; settings.colorimeterMode = "l"; settings.spectrometerMode = "n"
        var common = CalibrationSettings(); common.observer = "S&B 1955_2"
        let args = try settings.command(display: 1, instrument: 1, observer: common).arguments
        XCTAssertFalse(args.contains("-S"))
        XCTAssertEqual(args[args.firstIndex(of: "-o")! + 1], "1955_2")
        XCTAssertEqual(args[args.firstIndex(of: "-y")! + 1], "l")
        XCTAssertEqual(args[args.firstIndex(of: "-z")! + 1], "n")
        common.observer = "1964_10c"
        XCTAssertThrowsError(try settings.command(display: 1, instrument: 1, observer: common))
    }

    func testCustomObserverEnablesConversionBeforeSelectingTheFileForArgyllSources() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionObserverTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let reference = root.appendingPathComponent("reference.ti3"), target = root.appendingPathComponent("target.ti3")
        try Data("fixture".utf8).write(to: reference); try Data("fixture".utf8).write(to: target)
        var observer = CalibrationSettings(); observer.observer = root.appendingPathComponent("custom observer.cmf").path
        for source in [CorrectionSource.instrument, .files] {
            var settings = CorrectionSettings(); settings.kind = .ccmx; settings.source = source
            settings.referenceFile = reference.path; settings.colorimeterFile = target.path
            let args = try settings.command(display: 1, instrument: 1, observer: observer).arguments
            let values = args.indices.filter { args[$0] == "-o" }.map { args[$0 + 1] }
            XCTAssertEqual(values, ["1931_2", observer.observer])
        }
    }

    func testFileRefreshModeIsValidatedWhileMeasurementRateRemainsInactive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionRefreshTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appendingPathComponent("input.ti3"); try Data("fixture".utf8).write(to: input)
        var settings = CorrectionSettings(); settings.kind = .ccmx; settings.source = .files
        settings.referenceFile = input.path; settings.colorimeterFile = input.path
        settings.refresh = "n"; settings.refreshRate = "invalid inactive rate"; settings.nonAdaptive = true
        let args = try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()).arguments
        let values = args.indices.filter { args[$0] == "-Y" }.map { args[$0 + 1] }
        XCTAssertEqual(values, ["n"])
        settings.refresh = "invalid"
        XCTAssertThrowsError(try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()))
    }

    func testFileInputsWithCommasAreCopiedToStableNamesAndIgnoreInactiveMeasureSettings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionTests \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let reference = root.appendingPathComponent("reference, original.ti3"), target = root.appendingPathComponent("target, original.ti3")
        try Data("reference data".utf8).write(to: reference); try Data("target data".utf8).write(to: target)
        let output = root.appendingPathComponent("Session"); try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var settings = CorrectionSettings(); settings.kind = .ccmx; settings.source = .files
        settings.referenceFile = reference.path; settings.colorimeterFile = target.path; settings.steps = 100; settings.refreshRate = "bad"
        let args = try settings.command(display: 0, instrument: 100, observer: CalibrationSettings()).arguments
        XCTAssertEqual(args[args.firstIndex(of: "-f")! + 1], "reference.ti3,colorimeter.ti3")
        for flag in ["-c100", "-d0", "-H", "-P", "-s100", "-Y"] { XCTAssertFalse(args.contains(flag)) }
        try settings.copyInputs(to: output)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("reference.ti3")), Data("reference data".utf8))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("colorimeter.ti3")), Data("target data".utf8))
        settings.colorimeterFile = ""
        XCTAssertThrowsError(try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()))
        settings.kind = .ccss
        XCTAssertNoThrow(try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()))
    }

    func testManagedFlagsAndOutputValidationKeepTheVisibleControlsAuthoritative() throws {
        for extra in ["-S", "-f somewhere.ti3", "-E other", "-d2", "-o 2015_2", "-Y n"] {
            var settings = CorrectionSettings(); settings.extra = extra
            XCTAssertThrowsError(try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()))
        }
        for name in ["../file", "folder/file", "-option", "wrong.ccmx", ""] {
            var settings = CorrectionSettings(); settings.fileName = name
            XCTAssertThrowsError(try settings.outputName())
        }
        var settings = CorrectionSettings(); settings.fileName = "My display.CCSS"
        XCTAssertEqual(try settings.outputName(), "My display.ccss")
        settings.refreshRate = "151"
        XCTAssertThrowsError(try settings.command(display: 1, instrument: 1, observer: CalibrationSettings()))
        settings.refreshRate = "120"; settings.extra = "-N -D 1"
        XCTAssertNoThrow(try settings.command(display: 1, instrument: 40, observer: CalibrationSettings()))
        XCTAssertThrowsError(try settings.command(display: 1, instrument: 41, observer: CalibrationSettings()))
    }

    func testReadsBothCorrectionFormatsIncludingDeclaredMetadata() throws {
        let ccmx = try CorrectionDocument(text: matrix)
        XCTAssertEqual(ccmx.kind, .ccmx); XCTAssertEqual(ccmx.matrix, [[1,0,0], [0,1,0], [0,0,1]])
        XCTAssertEqual(ccmx.metadata["TECHNOLOGY"], "LCD")
        let ccss = try CorrectionDocument(text: spectral)
        XCTAssertEqual(ccss.kind, .ccss); XCTAssertNil(ccss.matrix)
        XCTAssertEqual(ccss.spectralBands, 4); XCTAssertEqual(ccss.sampleCount, 2); XCTAssertEqual(ccss.wavelengthRange, "380–410 nm")
    }

    func testRejectsIncompleteAndNonfiniteCorrectionData() {
        for bad in [matrix.replacingOccurrences(of: "NUMBER_OF_SETS 3", with: "NUMBER_OF_SETS 2"),
                    matrix.replacingOccurrences(of: "1.0", with: "nan"), spectral.replacingOccurrences(of: "SPEC_390", with: "SPEC_380"),
                    spectral.replacingOccurrences(of: "SPECTRAL_NORM \"100\"", with: "SPECTRAL_NORM \"0\""), "CMF\n"] {
            XCTAssertThrowsError(try CorrectionDocument(text: bad))
        }
    }

    func testMenuActionsAreAvailableOnlyAtTheCurrentMainMenu() {
        let pending = "Press 1 .. 4:\n1) Select an instrument\n2) Measure test patches\n3) [ Save Colorimeter Calibration Spectral Set ]\n4) Exit\n"
        let ready = pending.replacingOccurrences(of: "[ Save Colorimeter Calibration Spectral Set ]", with: "Save Colorimeter Calibration Spectral Set")
        XCTAssertTrue(CorrectionMenu.isReady(in: pending)); XCTAssertTrue(OutputParser.awaitingInput(in: pending))
        XCTAssertFalse(CorrectionMenu.canSave(in: pending)); XCTAssertTrue(CorrectionMenu.canSave(in: ready))
        XCTAssertFalse(CorrectionMenu.canSave(in: ready + pending))
        let tile = ready + "Place the instrument on its reflective white reference, then hit any key to continue:"
        XCTAssertFalse(CorrectionMenu.isReady(in: tile)); XCTAssertTrue(OutputParser.awaitingInput(in: tile))
        XCTAssertTrue(OutputParser.awaitingInput(in: "Not saved yet, are you sure ? (y/n):"))
        XCTAssertTrue(Command(.ccxxmake, ["-??"], title: "Help").isHelpRequest)
    }

    func testCorrectionProgressRequiresExplicitReadingsAndUsesTheCurrentInstrumentMenu() {
        let first = """
        1) Select an instrument, Currently 2 ( 'usb49: (X-Rite i1 Pro 3)')
        Calibration complete
        patch 19 of 19
        """
        XCTAssertFalse(CorrectionProgress(output: first).referenceMeasured)
        let reference = first + "\n[Got spectrometer readings]\n"
        XCTAssertTrue(CorrectionProgress(output: reference).referenceMeasured)
        XCTAssertFalse(CorrectionProgress(output: reference).colorimeterMeasured)
        let choose = reference + """
        '1'
            1 = 'hid33: (X-Rite i1 DisplayPro, ColorMunki Display)'
            2 = 'usb49: (X-Rite i1 Pro 3)'
            3 = 'unavailable instrument' !! Disabled - no firmware !!
        Select device 1 - 3:
        """
        let progress = CorrectionProgress(output: choose.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(progress.selectedInstrument?.id, 2)
        XCTAssertEqual(progress.instrumentChoices.map(\.id), [1, 2])
        XCTAssertTrue(progress.instrumentChoices[0].name.contains("i1 DisplayPro"))
        let placement = choose + "\nPlace instrument on test window.\nHit Esc or Q to give up, any other key to continue:"
        XCTAssertTrue(CorrectionProgress(output: placement).instrumentChoices.isEmpty)
        let both = placement + "\n[Got colorimeter readings]\n1) Select an instrument, Currently 1 ( 'hid33: (X-Rite i1 DisplayPro, ColorMunki Display)')\n"
        XCTAssertTrue(CorrectionProgress(output: both).referenceMeasured)
        XCTAssertTrue(CorrectionProgress(output: both).colorimeterMeasured)
        XCTAssertEqual(CorrectionProgress(output: both).selectedInstrument?.id, 1)
    }
}
