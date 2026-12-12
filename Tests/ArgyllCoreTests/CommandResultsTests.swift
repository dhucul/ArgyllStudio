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

extension CommandResultsTests {
    func testCGATSRejectsShiftedRowsAndJoinedQuotedCells() throws {
        let matrix = """
        CCMX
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
        """
        let rows = "1 0 0\n0 1 0"
        let valid = matrix.replacingOccurrences(of: rows, with: "\"1\" 0 0 # red\n\n0 1 0")
        for separator in ["\n", "\r\n", "\r"] {
            let text = valid.replacingOccurrences(of: "\n", with: separator)
            XCTAssertEqual(try CorrectionDocument(text: text).matrix?.first, [1, 0, 0])
        }
        for malformed in ["1 0\n0 0 1 0", "1 0 0 0\n1 0", "\"1\"0 0\n0 1 0", "1 0 0 0 1 0"] {
            XCTAssertThrowsError(try CorrectionDocument(text: matrix.replacingOccurrences(of: rows, with: malformed)))
        }
    }

    func testNormalizedMonitorWhiteRequiresThreeFiniteComponents() throws {
        func chart(_ white: String) throws -> MonitorMeasurements {
            try MonitorMeasurements(text: """
            CTI3
            DEVICE_CLASS DISPLAY
            COLOR_REP RGB_XYZ
            TARGET_INSTRUMENT "Test meter"
            NORMALIZED_TO_Y_100 YES
            LUMINANCE_XYZ_CDM2 "\(white)"
            NUMBER_OF_FIELDS 6
            BEGIN_DATA_FORMAT
            RGB_R RGB_G RGB_B XYZ_X XYZ_Y XYZ_Z
            END_DATA_FORMAT
            NUMBER_OF_SETS 1
            BEGIN_DATA
            100 100 100 95 100 109
            END_DATA
            """)
        }
        XCTAssertEqual(try chart("0 120 0").readings[SIMD3(repeating: 100)]?.first?.y, 120)
        for invalid in ["? 120 110", "95 120 nan", "inf 120 110", "95 0 110", "95 120"] {
            XCTAssertThrowsError(try chart(invalid), invalid)
        }
    }

    func testReportIgnoresUnrelatedLabelsAndRequiresValuesOnTheSameLine() throws {
        let report = "   White level = 120\r\n\tWhite chromaticity coordinates .31, .33"
        let noise = "NonWhite level = 88\nNonWhite chromaticity coordinates .4, .4\nNonWhite Correlated Color Temperature = 7000K\n"
        XCTAssertNil(WhiteReading(reportOutput: noise, method: "Report"))
        let reading = try XCTUnwrap(WhiteReading(reportOutput: noise + report, method: "Report"))
        XCTAssertEqual(reading.luminance, 120)
        XCTAssertEqual(reading.x, 0.31)
        XCTAssertNil(reading.cct)
        let split = report.replacingOccurrences(of: "= 120", with: "=\n120")
        XCTAssertNil(WhiteReading(reportOutput: split, method: "Report"))
    }

    func testStripPassTotalsIncludePaddingAndRejectMalformedLists() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func count(_ passes: String) throws -> Int {
            try """
            CTI2
            STEPS_IN_PASS "2"
            PASSES_IN_STRIPS2 "\(passes)"
            NUMBER_OF_FIELDS 2
            BEGIN_DATA_FORMAT
            SAMPLE_ID SAMPLE_LOC
            END_DATA_FORMAT
            NUMBER_OF_SETS 4
            BEGIN_DATA
            1 A1
            2 A2
            3 B1
            0 B2
            END_DATA
            """.write(to: file, atomically: true, encoding: .utf8)
            return try PrintedStripChart.validateLayout(at: file)
        }
        XCTAssertEqual(try count("1, 1"), 3)
        XCTAssertEqual(try count("2"), 3)
        for invalid in ["", "abc", "1", "3", "2,0", "1,,1", "2,", "1,-1", String(Int.max)] {
            XCTAssertThrowsError(try count(invalid), invalid)
        }
    }

    func testSpotOnlyCSVPreservesLowRangeAndUnknownStatus() throws {
        let sample = NativeMeterReading(x: 0.1, y: 0.1, z: 0.1, spectrum: [], minimumChromaticityLuminance: 0.2)
        let low = WhiteReading(native: sample, instrument: DirectInstrument.spectrometer.rawValue)
        let unknown = try XCTUnwrap(WhiteReading(output: "Yxy: 120 .31 .33"))
        let lines = WhiteReading.csv([low, unknown]).components(separatedBy: "\n")
        XCTAssertFalse(lines[0].contains("Greyscale %"))
        XCTAssertEqual(lines.map { $0.components(separatedBy: ",").last }, ["Below range", "Yes", ""])
    }
}
