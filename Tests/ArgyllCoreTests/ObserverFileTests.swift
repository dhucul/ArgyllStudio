import XCTest
@testable import ArgyllCore

final class ObserverFileTests: XCTestCase {
    // Synthetic parser fixtures only. These are not Apple CMF 2026 curves.
    private let csv = "wavelength_nm,x_bar,y_bar,z_bar\n380,0.1,0.2,0.3\n390,-0.05,0.4,0.6\n400,0.2,0.3,0.1\n410,0.3,0.1,0.05\n"

    func testCSVConversionPreservesScaleNegativeValuesAndCurveOrder() throws {
        let document = try CMFDocument(text: csv, csv: true)
        XCTAssertEqual(document.wavelengths, [380, 390, 400, 410])
        XCTAssertEqual(document.curves[0], [0.1, -0.05, 0.2, 0.3])
        XCTAssertEqual(document.curves[1], [0.2, 0.4, 0.3, 0.1])
        XCTAssertEqual(document.curves[2], [0.3, 0.6, 0.1, 0.05])
        let reloaded = try CMFDocument(text: document.argyllText)
        XCTAssertEqual(reloaded.curves, document.curves)
        XCTAssertEqual(reloaded.normalization, 1)
    }

    func testNativeCMFPreservesNormalizationAndAcceptsAdditionalSampleIDField() throws {
        var native = try CMFDocument(text: csv, csv: true).argyllText
        native = native.replacingOccurrences(of: #"SPECTRAL_NORM "[^"\n]*""#, with: "SPECTRAL_NORM \"100\"", options: .regularExpression)
        native = native.replacingOccurrences(of: "NUMBER_OF_FIELDS 4", with: "NUMBER_OF_FIELDS 5")
        native = native.replacingOccurrences(of: "BEGIN_DATA_FORMAT\n", with: "BEGIN_DATA_FORMAT\nSAMPLE_ID ")
        let lines = native.components(separatedBy: .newlines)
        let start = lines.firstIndex(of: "BEGIN_DATA")!
        native = lines.enumerated().map { index, line in (start + 1...start + 3).contains(index) ? "\(index - start) " + line : line }.joined(separator: "\n")
        let document = try CMFDocument(text: native)
        XCTAssertEqual(document.normalization, 100)
        XCTAssertEqual(try CMFDocument(text: document.argyllText).normalization, 100)
        XCTAssertEqual(document.curves[0][1], -0.05)
    }

    func testDeclaredKeywordsAreSeparateFromTheirMetadataValues() throws {
        let original = try CMFDocument(text: csv, csv: true)
        let declarations = ["SPECTRAL_BANDS", "SPECTRAL_START_NM", "SPECTRAL_END_NM", "SPECTRAL_NORM"]
            .map { "KEYWORD \"\($0)\" # declares a keyword, not its value" }.joined(separator: "\n")
        for declared in [original.argyllText.replacingOccurrences(of: "CMF\n", with: "CMF\n" + declarations + "\n"),
                         original.argyllText.replacingOccurrences(of: "BEGIN_DATA_FORMAT", with: declarations + "\nBEGIN_DATA_FORMAT")] {
            let imported = try CMFDocument(text: declared)
            XCTAssertEqual(imported.wavelengths, original.wavelengths)
            XCTAssertEqual(imported.curves, original.curves)
            XCTAssertEqual(imported.normalization, original.normalization)
        }
    }

    func testQuotedMetadataCannotBeMistakenForSectionMarkersOrKeywordNames() throws {
        let original = try CMFDocument(text: csv, csv: true)
        let native = original.argyllText
            .replacingOccurrences(of: "DESCRIPTOR \"Imported observer sensitivities\"", with: "DESCRIPTOR \"BEGIN_DATA\"\nORIGINATOR \"SPECTRAL_BANDS\"\nCREATED \"NUMBER_OF_SETS\"")
        let imported = try CMFDocument(text: native)
        XCTAssertEqual(imported.curves, original.curves)
        XCTAssertEqual(imported.wavelengths, original.wavelengths)
    }

    func testDeclarationWithoutTheRequiredMetadataValueIsRejected() throws {
        let native = try CMFDocument(text: csv, csv: true).argyllText
            .replacingOccurrences(of: "SPECTRAL_BANDS \"4\"", with: "KEYWORD \"SPECTRAL_BANDS\"")
        XCTAssertThrowsError(try CMFDocument(text: native))
    }

    func testRejectsCoordinatesNonfiniteValuesUnevenSamplingAndMalformedTables() throws {
        for bad in ["x,y\n0.3144,0.3302", csv.replacingOccurrences(of: "390,", with: "391,"), csv.replacingOccurrences(of: "-0.05", with: "nan"), csv.replacingOccurrences(of: "410,", with: "400,"), "wavelength_nm,x_bar,y_bar,z_bar\n380,0,0,0"] {
            XCTAssertThrowsError(try CMFDocument(text: bad, csv: true), bad)
        }
        let native = try CMFDocument(text: csv, csv: true).argyllText
        for bad in [native.replacingOccurrences(of: "NUMBER_OF_SETS 3", with: "NUMBER_OF_SETS 2"), native.replacingOccurrences(of: "SPEC_390", with: "SPEC_380"), native.replacingOccurrences(of: "MEAS_TYPE \"SENSITIVITY\"", with: "MEAS_TYPE \"EMISSION\""), native.replacingOccurrences(of: #"SPECTRAL_START_NM "[^"\n]*""#, with: "SPECTRAL_START_NM \"-1e300\"", options: .regularExpression), native + "CMF\n"] {
            XCTAssertThrowsError(try CMFDocument(text: bad), bad)
        }
    }

    func testAppleSelectionCannotRunWithoutItsDataOrFallBackToAnotherObserver() {
        var settings = CalibrationSettings(); settings.observer = ObserverFile.appleSelection
        XCTAssertThrowsError(try settings.report(raw: true))
        XCTAssertThrowsError(try settings.report(raw: false))
        XCTAssertThrowsError(try settings.whiteMeasurement(extra: ""))
        XCTAssertThrowsError(try settings.plan(base: "monitor"))
        XCTAssertThrowsError(try settings.instrumentArguments)
    }

    func testManagedImportSurvivesSourceRemovalUsesOneArgumentAndDetectsChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ObserverTests \(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("Generic fixture.csv")
        try csv.write(to: source, atomically: true, encoding: .utf8)
        let file = try ObserverFile.importFile(source, directory: root.appendingPathComponent("Managed files"))
        try FileManager.default.removeItem(at: source)
        try file.validate()
        var settings = CalibrationSettings(); settings.observer = ObserverFile.appleSelection; settings.appleObserver = file; settings.workflow = .detailed
        let commands = try settings.plan(base: "monitor") + [settings.report(raw: true), settings.report(raw: false), settings.whiteMeasurement(extra: "")]
        for command in commands where [.dispcal, .dispread, .spotread].contains(command.tool) {
            let flag = try XCTUnwrap(command.arguments.firstIndex(of: "-Q"))
            XCTAssertEqual(command.arguments[flag + 1], file.path)
            XCTAssertFalse(command.arguments.contains(ObserverFile.appleSelection))
        }
        let restored = try JSONDecoder().decode(CalibrationSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(restored.appleObserver, file)
        XCTAssertEqual(try restored.observerArgument(), file.path)
        try Data("changed".utf8).write(to: URL(fileURLWithPath: file.path))
        XCTAssertThrowsError(try restored.report(raw: true))
    }

    func testOlderSettingsAndReadingsRemainDecodable() throws {
        let settings = CalibrationSettings()
        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(CalibrationSettings.self, from: data)
        XCTAssertNil(restored.appleObserver); XCTAssertNil(restored.customObserver)
        XCTAssertEqual(restored.observer, "1931_2")
        let reading = try XCTUnwrap(WhiteReading(output: "Yxy: 120 0.3127 0.3290"))
        let old = try JSONEncoder().encode(reading)
        let reloaded = try JSONDecoder().decode(WhiteReading.self, from: old)
        XCTAssertNil(reloaded.observer); XCTAssertEqual(reloaded.observerDescription, "Observer not recorded")
    }

    func testReadingExportRetainsObserverIdentityAndQuotesFileNames() throws {
        var reading = try XCTUnwrap(WhiteReading(output: "Yxy: 120 0.3144 0.3302"))
        reading.observer = ObserverFile.appleSelection
        reading.observerName = "Imported, \"test\" CMF"; reading.observerSHA256 = "fixture-hash"
        let csv = WhiteReading.csv([reading])
        XCTAssertTrue(csv.contains("Observer SHA-256,Y,Y unit"))
        XCTAssertTrue(csv.contains("\"Imported, \"\"test\"\" CMF\""))
        XCTAssertTrue(csv.contains("fixture-hash,120.0,Y · selected CMF"))
        XCTAssertEqual(reading.luminanceUnit, "Y · selected CMF")
        reading.observer = "1931_2"
        XCTAssertEqual(reading.luminanceUnit, "cd/m²")
    }
}
