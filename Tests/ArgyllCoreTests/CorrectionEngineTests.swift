import XCTest
@testable import ArgyllCore

/// Optional numerical integration checks. All data is synthetic and -f prevents
/// instrument interaction; no calibration or live display measurement is run.
final class CorrectionEngineTests: XCTestCase {
    func testDefaultObserverAcceptsXYZOnlyReferenceMeasurements() throws {
        let fixture = try EngineFixture(); defer { fixture.cleanup() }
        let xyzReference = fixture.root.appendingPathComponent("xyz-reference.ti3")
        try fixture.xyzOnly(fixture.reference, destination: xyzReference, spectralInstrument: true)
        var settings = fixture.settings
        settings.referenceFile = xyzReference.path
        let document = try fixture.create(settings, observer: CalibrationSettings())
        try assertDiagonal(document, [1, 1, 1])
    }

    func testCustomObserverActuallyChangesTheComputedCorrection() throws {
        let fixture = try EngineFixture(); defer { fixture.cleanup() }
        var observer = CalibrationSettings()
        observer.observer = ObserverFile.customSelection
        observer.customObserver = try ObserverFile.importFile(fixture.doubleXObserver, directory: fixture.root.appendingPathComponent("Imported observer"))
        let document = try fixture.create(fixture.settings, observer: observer)
        try assertDiagonal(document, [2, 1, 1])
        XCTAssertEqual(document.nativeObserverCompatibility, .other)
    }

    func testFileModeCanSupplyMissingRefreshMetadata() throws {
        let fixture = try EngineFixture(); defer { fixture.cleanup() }
        let target = fixture.root.appendingPathComponent("target-without-refresh.ti3")
        let text = try String(contentsOf: fixture.colorimeter, encoding: .utf8)
        try text.components(separatedBy: .newlines).filter { !$0.hasPrefix("DISPLAY_TYPE_REFRESH") }.joined(separator: "\n")
            .write(to: target, atomically: true, encoding: .utf8)
        var settings = fixture.settings
        settings.colorimeterFile = target.path; settings.refresh = "n"
        let document = try fixture.create(settings, observer: CalibrationSettings())
        XCTAssertEqual(document.metadata["DISPLAY_TYPE_REFRESH"], "NO")
        try assertDiagonal(document, [1, 1, 1])
    }

    private func assertDiagonal(_ document: CorrectionDocument, _ diagonal: [Double]) throws {
        let matrix = try XCTUnwrap(document.matrix)
        for row in 0..<3 {
            for column in 0..<3 { XCTAssertEqual(matrix[row][column], row == column ? diagonal[row] : 0, accuracy: 0.0001) }
        }
    }
}

private struct EngineFixture {
    let bin: URL
    let root: URL
    var reference: URL { root.appendingPathComponent("reference.ti3") }
    var colorimeter: URL { root.appendingPathComponent("colorimeter.ti3") }
    var doubleXObserver: URL { root.appendingPathComponent("double-x.cmf") }
    var settings: CorrectionSettings {
        var settings = CorrectionSettings(); settings.kind = .ccmx; settings.source = .files
        settings.referenceFile = reference.path; settings.colorimeterFile = colorimeter.path
        settings.name = "SYNTHETIC TEST ONLY"
        return settings
    }

    init() throws {
        guard let directory = ToolLocator.standardDirectories.map({ URL(fileURLWithPath: $0) }).first(where: {
            FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("ccxxmake").path)
                && FileManager.default.isExecutableFile(atPath: $0.appendingPathComponent("spec2cie").path)
        }) else { throw XCTSkip("Numerical correction checks need installed ccxxmake and spec2cie.") }
        bin = directory
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionEngineTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            let waves = Array(stride(from: 380, through: 730, by: 10))
            let centres = [620.0, 535.0, 450.0]
            let curves = centres.map { centre in waves.map { wave in exp(-0.5 * pow((Double(wave) - centre) / 25, 2)) } }
            func observerText(doubleX: Bool) throws -> String {
                let rows = waves.enumerated().map { index, wave in
                    [String(wave), String(curves[0][index] * (doubleX ? 2 : 1)), String(curves[1][index]), String(curves[2][index])].joined(separator: ",")
                }
                return try CMFDocument(text: "wavelength_nm,x_bar,y_bar,z_bar\n" + rows.joined(separator: "\n"), csv: true).argyllText
            }
            let base = root.appendingPathComponent("base.cmf")
            try observerText(doubleX: false).write(to: base, atomically: true, encoding: .utf8)
            try observerText(doubleX: true).write(to: doubleXObserver, atomically: true, encoding: .utf8)
            let fields = ["SAMPLE_ID", "RGB_R", "RGB_G", "RGB_B", "XYZ_X", "XYZ_Y", "XYZ_Z"] + waves.map { "SPEC_\($0)" }
            let patches = [[100, 0, 0], [0, 100, 0], [0, 0, 100], [100, 100, 100]]
            let samples = patches.enumerated().map { index, rgb -> String in
                let spectrum = waves.indices.map { band in (0..<3).reduce(0.0) { $0 + curves[$1][band] * Double(rgb[$1]) / 100 } }
                return ([String(index + 1)] + rgb.map { String(format: "%.1f", Double($0)) } + ["1.0", "1.0", "1.0"] + spectrum.map { String($0) }).joined(separator: " ")
            }
            let raw = root.appendingPathComponent("reference-raw.ti3")
            let text = """
            CTI3
            DESCRIPTOR "SYNTHETIC TEST ONLY"
            DEVICE_CLASS "DISPLAY"
            COLOR_REP "RGB_XYZ"
            TARGET_INSTRUMENT "Synthetic reference"
            INSTRUMENT_TYPE_SPECTRAL "YES"
            NORMALIZED_TO_Y_100 "NO"
            DISPLAY_TYPE_REFRESH "NO"
            DISPLAY_TYPE_BASE_ID "1"
            SPECTRAL_BANDS "36"
            SPECTRAL_START_NM "380"
            SPECTRAL_END_NM "730"
            SPECTRAL_NORM "1"
            NUMBER_OF_FIELDS \(fields.count)
            BEGIN_DATA_FORMAT
            \(fields.joined(separator: " "))
            END_DATA_FORMAT
            NUMBER_OF_SETS 4
            BEGIN_DATA
            \(samples.joined(separator: "\n"))
            END_DATA
            """
            try text.write(to: raw, atomically: true, encoding: .utf8)
            try run("spec2cie", ["-o", base.path, raw.path, reference.path], directory: root)
            try xyzOnly(reference, destination: colorimeter, spectralInstrument: false)
        } catch { try? FileManager.default.removeItem(at: root); throw error }
    }

    func xyzOnly(_ source: URL, destination: URL, spectralInstrument: Bool) throws {
        let table = try CGATSTable(text: String(contentsOf: source, encoding: .utf8), signatures: ["CTI3"], context: "Test fixture")
        let keep = table.fields.indices.filter { !table.fields[$0].hasPrefix("SPEC_") }
        var metadata = table.metadata.filter { !$0.key.hasPrefix("SPECTRAL_") }
        metadata["NUMBER_OF_FIELDS"] = String(keep.count)
        metadata["INSTRUMENT_TYPE_SPECTRAL"] = spectralInstrument ? "YES" : "NO"
        let header = metadata.keys.sorted().map { $0 + " \"" + metadata[$0]! + "\"" }.joined(separator: "\n")
        let rows = stride(from: 0, to: table.samples.count, by: table.fields.count).map { offset in keep.map { table.samples[offset + $0] }.joined(separator: " ") }
        try ("CTI3\n" + header + "\nBEGIN_DATA_FORMAT\n" + keep.map { table.fields[$0] }.joined(separator: " ") + "\nEND_DATA_FORMAT\nBEGIN_DATA\n" + rows.joined(separator: "\n") + "\nEND_DATA\n")
            .write(to: destination, atomically: true, encoding: .utf8)
    }

    func create(_ settings: CorrectionSettings, observer: CalibrationSettings) throws -> CorrectionDocument {
        let directory = root.appendingPathComponent("Session-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try settings.copyInputs(to: directory)
        let command = try settings.command(display: 1, instrument: 1, observer: observer)
        try run(command.tool.rawValue, command.arguments, directory: directory)
        return try CorrectionDocument(url: directory.appendingPathComponent(try settings.outputName()))
    }

    func run(_ tool: String, _ arguments: [String], directory: URL) throws {
        let process = Process(); process.executableURL = bin.appendingPathComponent(tool)
        process.arguments = arguments; process.currentDirectoryURL = directory
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "CorrectionEngineTests", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: output, as: UTF8.self)])
        }
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
