import XCTest
@testable import ArgyllCore

final class CommandResultsTests: XCTestCase {
    func testYxyRequiresAnIndependentLabelAndSeparator() throws {
        for label in ["notYxy: ", "Yxy", "xyYxy="] {
            XCTAssertNil(WhiteReading(output: "Result is " + label + "120 .31 .32"))
        }
        for label in ["Yxy: ", "Yxy ", "Yxy=", "Yxy\t"] {
            XCTAssertEqual(WhiteReading(output: "Result is " + label + "120 .31 .32")?.luminance, 120)
        }
    }

    func testNonpositiveTemperatureIsDiscardedWithoutLosingTheReading() throws {
        for kelvin in ["0", "-1", "1e309"] {
            let spot = try XCTUnwrap(WhiteReading(output: "Result is Yxy: 120 .31 .32, CCT = \(kelvin)K"))
            let report = try XCTUnwrap(WhiteReading(reportOutput: """
            White level = 120
            White chromaticity coordinates .31, .32
            White Correlated Color Temperature = \(kelvin)K
            """, method: "Report"))
            XCTAssertNil(spot.cct)
            XCTAssertNil(report.cct)
            XCTAssertEqual(spot.luminance, 120)
            XCTAssertEqual(report.luminance, 120)
        }
    }

    func testMonitorCalibrationRequiresDisplayAndRGBMetadata() throws {
        let valid = """
        CAL
        DEVICE_CLASS "DISPLAY"
        COLOR_REP "RGB"
        NUMBER_OF_FIELDS 4
        BEGIN_DATA_FORMAT
        RGB_I RGB_R RGB_G RGB_B
        END_DATA_FORMAT
        NUMBER_OF_SETS 2
        BEGIN_DATA
        0 0 0 0
        1 1 1 1
        END_DATA
        """
        func validate(_ text: String) throws {
            let table = try CGATSTable(text: text, signatures: ["CAL"], context: "Display calibration")
            try CommandResults.validateCalibration(table)
        }
        try validate(valid)
        for (field, value) in [("DEVICE_CLASS", "DISPLAY"), ("COLOR_REP", "RGB")] {
            let line = "\(field) \"\(value)\""
            XCTAssertThrowsError(try validate(valid.replacingOccurrences(of: line, with: "")))
        }
        XCTAssertThrowsError(try validate(valid.replacingOccurrences(of: "DISPLAY", with: "OUTPUT")))
        XCTAssertThrowsError(try validate(valid.replacingOccurrences(of: "COLOR_REP \"RGB\"", with: "COLOR_REP \"CMYK\"")))
    }

    func testModeChangingFlagsDisableAbsoluteReadoutWithoutRemovingArguments() throws {
        for flag in ["-eb", "-eB", "-ew", "-eW", "-pb", "-pw", "-a", "-f", "-t", "-rw"] {
            let command = try CalibrationSettings().whiteMeasurement(extra: flag)
            XCTAssertTrue(command.arguments.contains(flag))
            XCTAssertFalse(SpotreadReadoutPolicy(arguments: command.arguments).supportsAbsoluteReadout, flag)
        }
    }

    func testReadoutPolicyFollowsEffectiveModeAndOutputFormat() throws {
        for extra in ["", "-H -Y a", "-Q 2015_2", "-a -e", "-eb -e", "-p", "-h -x", "-O /tmp/result.sp", "-X '/tmp/ambient -a correction.ccss'"] {
            let command = Command(.spotread, ["-v", "-e", "-x", "-T"] + (try Arguments.parse(extra)), title: "Unrestricted command")
            XCTAssertTrue(SpotreadReadoutPolicy(arguments: command.arguments).supportsAbsoluteReadout, extra)
        }
        for extra in ["-h", "-u", "-x -h", "-e -a", "-rw -e"] {
            let command = try CalibrationSettings().whiteMeasurement(extra: extra)
            XCTAssertFalse(SpotreadReadoutPolicy(arguments: command.arguments).supportsAbsoluteReadout, extra)
        }
    }

    func testVerificationInterpretsMismatchIndependentlyOfExitStatus() {
        let command = Command(.dispwin, ["-v", "-d1", "-V", "profile.icc"], title: "Verify")
        let mismatch = "Verify: 'profile.icc' is NOT loaded (discrepancy 12.0%)\r\nAbout to destroy dispwin object\r\n"
        XCTAssertEqual(CommandResults.calibrationVerification(in: mismatch), .notLoaded)
        XCTAssertNotNil(CommandResults.failure(for: command, output: mismatch))
        let match = "Verify: 'NOT a problem.icc' IS loaded (discrepancy 0.0%)\n"
        XCTAssertEqual(CommandResults.calibrationVerification(in: match), .loaded)
        XCTAssertNil(CommandResults.failure(for: command, output: match))
        XCTAssertNotNil(CommandResults.failure(for: command, output: "No verification result"))
    }

    func testVideoLUTWarningsCannotReportSuccessfulLoadOrInstall() {
        let command = Command(.dispwin, ["-Su", "-I", "profile.icc"], title: "Install")
        XCTAssertNotNil(CommandResults.failure(for: command, output: "dispwin: Warning - Unable to access VideoLUT so can't install calibration"))
        XCTAssertNotNil(CommandResults.failure(for: command, output: "Calibration not loaded because there is no access to the VideoLUT"))
        XCTAssertNil(CommandResults.failure(for: command, output: "Installed 'profile.icc' and made it the default"))
    }

    func testWhitePatchHoldsManuallyWithoutAutomaticLUTTests() {
        let patch = CalibrationSettings().whitePatch()
        XCTAssertTrue(patch.arguments.contains("-m"))
        XCTAssertFalse(patch.arguments.contains("-Y"))
    }
}
