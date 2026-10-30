import XCTest
@testable import ArgyllCore

final class ControlContractTests: XCTestCase {
    func testInstrumentPortLimitsMatchTheSelectedTool() throws {
        var settings = CalibrationSettings(); settings.instrument = 50
        XCTAssertNoThrow(try settings.report(raw: true))
        XCTAssertNoThrow(try settings.plan(base: "monitor"))
        XCTAssertThrowsError(try settings.whiteMeasurement(extra: ""))
        settings.instrument = 40
        XCTAssertNoThrow(try settings.whiteMeasurement(extra: ""))
        settings.instrument = 51
        XCTAssertThrowsError(try settings.report(raw: true))
        XCTAssertThrowsError(try settings.plan(base: "monitor"))
    }
    func testDisplayReportsUseTheCorrectCaseSensitiveFlagAndExcludeTargets() throws {
        var settings = CalibrationSettings()
        settings.display = 2; settings.instrument = 3; settings.highResolution = true
        settings.observer = "2015_2"; settings.displayType = "l"
        settings.blackBackground = true; settings.videoRange = true; settings.drift = "bw"
        let raw = try settings.report(raw: true)
        XCTAssertEqual(raw.tool, .dispcal)
        XCTAssertEqual(Array(raw.arguments.prefix(2)), ["-R", "-v"])
        for flag in ["-d2", "-c3", "-H", "-Q", "2015_2", "-y", "l", "-F", "-E", "-Ibw", "-P"] { XCTAssertTrue(raw.arguments.contains(flag), flag) }
        for flag in ["-t6500", "-b120", "-g2.2", "-o", "-r"] { XCTAssertFalse(raw.arguments.contains(flag), flag) }
        XCTAssertEqual(Array(try settings.report(raw: false).arguments.prefix(2)), ["-r", "-v"])
        XCTAssertTrue(raw.expectedFiles.isEmpty)
    }

    func testManagedControlsCannotBeSilentlyOverriddenByExtraFlags() throws {
        for extra in ["-q h", "-t5000", "-T5000", "-w0.3127,0.329", "-b100", "-m", "-d2", "-Q 2015_2", "-o different.icc"] {
            var settings = CalibrationSettings(); settings.calibrationExtra = extra
            XCTAssertThrowsError(try settings.plan(base: "monitor"), extra)
        }
        XCTAssertThrowsError(try CalibrationSettings().report(raw: true, extra: "-r"))
        XCTAssertThrowsError(try CalibrationSettings().whiteMeasurement(extra: "-H"))
        let raw = try Arguments.parse("-q h -t5000 -m -d2")
        XCTAssertEqual(raw, ["-q", "h", "-t5000", "-m", "-d2"], "Command lab keeps unrestricted flags")
    }

    func testControlScopesAndAdjustmentCheckboxMatchArgyllFlags() throws {
        var settings = CalibrationSettings(); settings.adjustControls = false
        XCTAssertTrue(try settings.plan(base: "monitor")[0].arguments.contains("-m"))
        settings.adjustControls = true; settings.workflow = .detailed; settings.spectral = true
        let plan = try settings.plan(base: "monitor")
        XCTAssertFalse(plan[0].arguments.contains("-m"))
        XCTAssertFalse(plan[0].arguments.contains("-s"))
        XCTAssertTrue(plan[2].arguments.contains("-s"))
        XCTAssertTrue(plan[3].arguments.contains("-as"))
        settings.spectral = false
        XCTAssertFalse(try settings.plan(base: "monitor")[2].arguments.contains("-s"))
    }

    func testInactiveDetailedOptionsDoNotInvalidateQuickWorkflow() throws {
        var settings = CalibrationSettings()
        settings.targetExtra = "'unfinished"
        XCTAssertNoThrow(try settings.plan(base: "monitor"))
        settings.workflow = .detailed
        XCTAssertThrowsError(try settings.plan(base: "monitor"))
    }

    func testSpotWhitePatchUsesTheSelectedWindowControls() {
        var settings = CalibrationSettings(); settings.display = 2; settings.patchScale = 1.5
        settings.blackBackground = true; settings.videoRange = true
        let arguments = settings.whitePatch().arguments
        for value in ["-d2", "-P", "0.5,0.5,1.50", "-F", "-E", "-m", "-C", "1,1,1"] { XCTAssertTrue(arguments.contains(value), value) }
    }

    func testNativeReportParsingUsesWhiteLevelAndClassicCCT() throws {
        let output = """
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
        let reading = try XCTUnwrap(WhiteReading(reportOutput: output, method: "Native display · -R"))
        XCTAssertEqual(reading.luminance, 123.45)
        XCTAssertEqual(reading.x, 0.3127)
        XCTAssertEqual(reading.y, 0.3290)
        XCTAssertEqual(reading.cct, 6504)
        XCTAssertEqual(reading.method, "Native display · -R")
        XCTAssertNil(WhiteReading(reportOutput: "White level = 123.45", method: "Native"))
    }

    func testReferenceCalibrationAndMenuPromptsAreDetectedWithoutStaleWaitingState() {
        let prompt = "Place the instrument on its reflective white reference S/N 0000000,\n and then hit any key to continue,\n or hit Esc or Q to abort: "
        XCTAssertTrue(OutputParser.awaitingInput(in: prompt))
        XCTAssertFalse(OutputParser.awaitingInput(in: prompt + "\nReading patch 2 of 10\n"))
        XCTAssertTrue(OutputParser.awaitingInput(in: "7) Continue on to calibration\n8) Exit\n"))
        XCTAssertTrue(OutputParser.awaitingInput(in: "Hit ESC or Q to exit, any other key to take a reading: "))
    }
}
