import Foundation
import CryptoKit

/// Spectral sensitivity curves, not a white-point offset or a colorimeter correction.
public struct CMFDocument {
    public let wavelengths: [Double]
    public let curves: [[Double]]
    public let normalization: Double

    public init(text: String, csv: Bool = false) throws {
        let clean = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        var wavelengths: [Double] = [], curves: [[Double]] = [], normalization = 1.0
        func invalid(_ message: String) -> ArgumentError { .invalid("Observer file: " + message) }
        if csv {
            let lines = clean.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            guard !lines.isEmpty else { throw invalid("the CSV is empty.") }
            var rows = try lines.map { line in
                try line.components(separatedBy: ",").map { cell in
                    let value = cell.trimmingCharacters(in: .whitespaces)
                    if !value.contains("\"") { return value }
                    guard value.count >= 2, value.first == "\"", value.last == "\"" else {
                        throw invalid("A quoted CSV field must have matching quotes.")
                    }
                    return String(value.dropFirst().dropLast())
                }
            }
            if let first = rows.first, first.first.flatMap(Double.init) == nil {
                let header = first.map { $0.lowercased() }
                guard header.count == 4, ["wavelength", "wavelength_nm", "nm"].contains(header[0]),
                      ["x", "x_bar", "xbar"].contains(header[1]), ["y", "y_bar", "ybar"].contains(header[2]),
                      ["z", "z_bar", "zbar"].contains(header[3]) else {
                    throw invalid("CSV columns must be wavelength_nm,x_bar,y_bar,z_bar, in that order.")
                }
                rows.removeFirst()
            }
            curves = [[], [], []]
            for row in rows {
                let values = row.compactMap(Double.init)
                guard row.count == 4, values.count == 4 else { throw invalid("each CSV row needs wavelength in nm and three numeric X/Y/Z sensitivities.") }
                wavelengths.append(values[0])
                for channel in 0..<3 { curves[channel].append(values[channel + 1]) }
            }
        } else {
            let table = try CGATSTable(text: clean, signatures: ["CMF"], context: "Observer file")
            let metadata = table.metadata, names = table.fields, samples = table.samples
            guard let bands = metadata["SPECTRAL_BANDS"].flatMap(Int.init), (4...601).contains(bands),
                  let start = metadata["SPECTRAL_START_NM"].flatMap(Double.init), start.isFinite,
                  let end = metadata["SPECTRAL_END_NM"].flatMap(Double.init), end.isFinite, start >= 100, end <= 2500, start < end,
                  let fields = metadata["NUMBER_OF_FIELDS"].flatMap(Int.init), fields > 0,
                  metadata["NUMBER_OF_SETS"] == "3" else { throw invalid("CMF metadata must describe 4–601 bands and exactly three X/Y/Z curves.") }
            if let value = metadata["SPECTRAL_NORM"] {
                guard let number = Double(value) else { throw invalid("SPECTRAL_NORM must be numeric.") }
                normalization = number
            }
            if let type = metadata["MEAS_TYPE"], type != "SENSITIVITY" { throw invalid("MEAS_TYPE must be SENSITIVITY for observer curves.") }
            guard names.count == fields, Set(names).count == fields, fields <= 1000, samples.count == fields * 3 else { throw invalid("field or sample counts do not match the metadata.") }
            wavelengths = (0..<bands).map { start + Double($0) * (end - start) / Double(bands - 1) }
            guard (end - start) / Double(bands - 1) >= 1 else { throw invalid("spectral intervals must be at least 1 nm.") }
            curves = [[], [], []]
            let columnByName = Dictionary(uniqueKeysWithValues: zip(names, names.indices))
            for wavelength in wavelengths {
                let name = String(format: "SPEC_%03d", Int(wavelength + 0.5))
                guard let column = columnByName[name] else { throw invalid("missing spectral field \(name).") }
                for channel in 0..<3 {
                    guard let value = Double(samples[channel * fields + column]) else { throw invalid("spectral sensitivities must be numeric.") }
                    curves[channel].append(value)
                }
            }
        }
        guard (4...601).contains(wavelengths.count), curves.count == 3,
              normalization.isFinite, normalization > 0,
              wavelengths.allSatisfy({ $0.isFinite && (100...2500).contains($0) }) else { throw invalid("invalid wavelength range, normalization or band count (4–601 required).") }
        let step = (wavelengths.last! - wavelengths[0]) / Double(wavelengths.count - 1)
        guard step >= 1, wavelengths.enumerated().allSatisfy({ abs($0.element - (wavelengths[0] + Double($0.offset) * step)) < 0.000001 }),
              Set(wavelengths.map { Int($0 + 0.5) }).count == wavelengths.count else { throw invalid("wavelengths must increase at uniform intervals of at least 1 nm; no resampling is performed.") }
        guard curves.allSatisfy({ $0.count == wavelengths.count && $0.allSatisfy(\.isFinite) && $0.contains(where: { $0 != 0 }) }) else { throw invalid("each X/Y/Z curve needs finite values and cannot be entirely zero.") }
        self.wavelengths = wavelengths; self.curves = curves; self.normalization = normalization
    }

    /// Preserve the supplied scale and negative sensitivities; never fit or normalize curves.
    public var argyllText: String {
        func number(_ value: Double) -> String { String(format: "%.17e", locale: Locale(identifier: "en_US_POSIX"), value) }
        let fields = wavelengths.map { String(format: "SPEC_%03d", Int($0 + 0.5)) }.joined(separator: " ")
        return "CMF\nDESCRIPTOR \"Imported observer sensitivities\"\nMEAS_TYPE \"SENSITIVITY\"\nSPECTRAL_BANDS \"\(wavelengths.count)\"\nSPECTRAL_START_NM \"\(number(wavelengths[0]))\"\nSPECTRAL_END_NM \"\(number(wavelengths.last!))\"\nSPECTRAL_NORM \"\(number(normalization))\"\nNUMBER_OF_FIELDS \(wavelengths.count)\nBEGIN_DATA_FORMAT\n\(fields)\nEND_DATA_FORMAT\nNUMBER_OF_SETS 3\nBEGIN_DATA\n" + curves.map { $0.map(number).joined(separator: " ") }.joined(separator: "\n") + "\nEND_DATA\n"
    }
}

public struct ObserverFile: Codable, Equatable, Sendable {
    public static let appleSelection = "apple_cmf_2026"
    public static let customSelection = "custom_cmf"
    public let path: String
    public let originalName: String
    public let sha256: String
    public let sourceSHA256: String
    public let importedAt: Date
    public let bands: Int
    public let startNM: Double
    public let endNM: Double

    public static func importFile(_ source: URL, directory: URL, directUSB: Bool = false) throws -> ObserverFile {
        let data = try read(source)
        guard let text = String(data: data, encoding: .utf8) else { throw ArgumentError.invalid("Observer files must be UTF-8 text.") }
        guard ["cmf", "csv"].contains(source.pathExtension.lowercased()) else { throw ArgumentError.invalid("Choose a .cmf file or a wavelength/X/Y/Z .csv file.") }
        let document = try CMFDocument(text: text, csv: source.pathExtension.lowercased() == "csv")
        if directUSB { try NativeObserver.validateImportedCoverage(document) }
        let normalized = Data(document.argyllText.utf8)
        let hash = digest(normalized)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(hash + ".cmf")
        try normalized.write(to: destination, options: .atomic)
        return ObserverFile(path: destination.path, originalName: source.lastPathComponent, sha256: hash,
                            sourceSHA256: digest(data), importedAt: Date(), bands: document.wavelengths.count,
                            startNM: document.wavelengths[0], endNM: document.wavelengths.last!)
    }

    public func validate() throws {
        _ = try document()
    }

    public func document() throws -> CMFDocument {
        let data = try Self.read(URL(fileURLWithPath: path))
        guard Self.digest(data) == sha256 else { throw ArgumentError.invalid("The imported observer file has changed. Import the original data again before measuring.") }
        guard let text = String(data: data, encoding: .utf8) else { throw ArgumentError.invalid("The observer file is not UTF-8 text.") }
        return try CMFDocument(text: text)
    }

    private static func read(_ url: URL) throws -> Data {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize, (1...1_048_576).contains(size) else {
            throw ArgumentError.invalid("Choose a regular observer data file smaller than 1 MB.")
        }
        return try Data(contentsOf: url)
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
