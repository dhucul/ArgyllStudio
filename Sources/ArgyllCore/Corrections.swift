import Foundation
import simd

public enum CorrectionKind: String, CaseIterable, Codable, Identifiable {
    case ccss = "CCSS", ccmx = "CCMX"
    public var id: String { rawValue }
    public var fileExtension: String { rawValue.lowercased() }
    public var detail: String {
        self == .ccss
            ? "Spectral samples for a display. Create with your i1Pro3 Plus alone, then use with a compatible colorimeter."
            : "A 3×3 correction for a particular colorimeter and display. Measure with both a reference spectrometer and that colorimeter."
    }
}

public enum CorrectionSource: String, CaseIterable, Codable, Identifiable {
    case direct = "Direct USB", files = "Existing .ti3 files", instrument = "Measure now"
    public var id: String { rawValue }
    public var title: String { self == .instrument ? "ArgyllCMS" : rawValue }
}

public struct CorrectionSettings: Codable {
    public var kind: CorrectionKind = .ccss
    public var source: CorrectionSource = .instrument
    public var name = "Display correction"
    public var displayName = ""
    public var fileName = "display-correction"
    public var technology = "l"
    public var steps = 3
    public var spectrometerMode = ""
    public var colorimeterMode = ""
    public var highResolution = true
    public var blackBackground = false
    public var patchScale = 1.0
    public var refresh = ""
    public var refreshRate = ""
    public var nonAdaptive = false
    public var referenceFile = ""
    public var colorimeterFile = ""
    public var extra = ""
    private var modeledReferenceColorimetry: NativeCorrelationReferenceColorimetry?
    public var referenceColorimetry: NativeCorrelationReferenceColorimetry {
        get { modeledReferenceColorimetry ?? .directUSB }
        set { modeledReferenceColorimetry = newValue == .directUSB ? nil : newValue }
    }
    public init() {}

    public func outputName() throws -> String {
        var name = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = "." + kind.fileExtension
        if name.lowercased().hasSuffix(ext) { name.removeLast(ext.count) }
        guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix("-"), name.utf8.count <= 180,
              !name.contains(where: { "/\\\n\r\u{0}".contains($0) }),
              ![".ccss", ".ccmx"].contains(where: { name.lowercased().hasSuffix($0) }) else {
            throw ArgumentError.invalid("Enter a short output filename without folders or a different correction extension.")
        }
        return name + ext
    }

    public func command(display: Int, instrument: Int, observer: CalibrationSettings) throws -> Command {
        guard source != .direct else { throw ArgumentError.invalid("Direct USB captures and fits the CCMX in the app.") }
        let output = try outputName()
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ArgumentError.invalid("Enter a correction description (-E).") }
        guard technology.count == 1, technology.first?.isASCII == true, technology.first?.isLetter == true || technology.first?.isNumber == true else {
            throw ArgumentError.invalid("Display technology (-t) needs one character from ccxxmake -??. Generic LCD is l.")
        }
        var args = ["-v"]
        if kind == .ccss { args.append("-S") }
        args += ["-t", technology, "-E", name]
        if !displayName.isEmpty { args += ["-I", displayName] }
        if kind == .ccmx {
            let value = try observer.observerArgument()
            guard value != "1964_10c" else { throw ArgumentError.invalid("ccxxmake 3.5.0 does not support 1964_10c. Select another observer for CCMX creation.") }
            // Omitting the standard observer preserves XYZ-only reference support.
            if value != "1931_2" {
                if CIEObserver(rawValue: value) == nil {
                    // ccxxmake 3.5.0 enables spectral conversion only for a built-in
                    // -o value. Enable it first, then select the requested curves.
                    args += ["-o", "1931_2"]
                }
                args += ["-o", value]
            }
        }
        guard ["", "r", "n"].contains(refresh) else { throw ArgumentError.invalid("Choose automatic, refresh or non-refresh mode.") }
        if !refresh.isEmpty { args += ["-Y", refresh] }
        if source == .files {
            try validateFileInputs()
            if kind == .ccmx, let target = try? MonitorMeasurements(url: URL(fileURLWithPath: colorimeterFile)),
               ColorimeterMeasurementEngine.recorded(in: target.metadata) == .directUSB {
                throw ArgumentError.invalid("Direct USB charts need the native CIE 1931 2° fitter. Select CIE 1931 2° and clear additional flags.")
            }
            // Inputs are copied into the new session: commas in source paths never
            // collide with ccxxmake's comma-separated -f syntax.
            args += ["-f", kind == .ccss ? "reference.ti3" : "reference.ti3,colorimeter.ti3"]
        } else {
            guard display >= 1, (1...40).contains(instrument) else { throw ArgumentError.invalid("ccxxmake accepts an initial instrument port (-c) from 1–40 and display numbers starting at 1.") }
            guard (1...16).contains(steps), patchScale.isFinite, (0.5...3).contains(patchScale) else { throw ArgumentError.invalid("Choose 1–16 patch steps and a patch scale from 0.5–3.") }
            args += ["-d\(display)", "-c\(instrument)", "-s\(steps)", "-P", "0.5,0.5,\(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), patchScale))"]
            if highResolution { args.append("-H") }
            if blackBackground { args.append("-F") }
            if !spectrometerMode.isEmpty { args += ["-z", spectrometerMode] }
            if kind == .ccmx, !colorimeterMode.isEmpty { args += ["-y", colorimeterMode] }
            if !refreshRate.isEmpty {
                guard let rate = Double(refreshRate), rate.isFinite, (5...150).contains(rate) else { throw ArgumentError.invalid("Refresh rate override must be 5–150 Hz, or blank.") }
                args += ["-Y", "R:" + refreshRate]
            }
            if nonAdaptive { args += ["-Y", "A"] }
        }
        args += try GuidedArguments.parse(extra, tool: .ccxxmake, managed: ["v", "S", "f", "t", "E", "I", "d", "c", "s", "P", "F", "H", "z", "y", "o", "O", "Y"])
        args.append(output)
        return Command(.ccxxmake, args, title: "Create \(kind.rawValue) correction", expectedFiles: [output])
    }

    public func copyInputs(to directory: URL) throws {
        guard source == .files else { return }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: referenceFile), to: directory.appendingPathComponent("reference.ti3"))
        if kind == .ccmx { try FileManager.default.copyItem(at: URL(fileURLWithPath: colorimeterFile), to: directory.appendingPathComponent("colorimeter.ti3")) }
    }

    public func validateFileInputs() throws {
        try validateInput(referenceFile, label: "Reference")
        if kind == .ccmx { try validateInput(colorimeterFile, label: "Colorimeter") }
    }

    private func validateInput(_ path: String, label: String) throws {
        let url = URL(fileURLWithPath: path)
        guard !path.isEmpty, url.pathExtension.lowercased() == "ti3",
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else {
            throw ArgumentError.invalid("Choose an existing, nonempty \(label.lowercased()) .ti3 measurement file.")
        }
    }
}

enum ColorimeterMeasurementEngine: String {
    case directUSB = "Direct USB"
    case argyllCMS = "ArgyllCMS"
    case unspecified = "Unspecified"

    static let keyword = "COLORIMETER_MEASUREMENT_ENGINE"

    static func recorded(in chart: [String: String]) -> Self {
        if let explicit = chart[keyword] { return Self(rawValue: explicit) ?? .unspecified }
        switch chart["ORIGINATOR"] {
        case "Argyll Studio Direct USB": return .directUSB
        case "Argyll dispread": return .argyllCMS
        default: return .unspecified
        }
    }
}

public struct CorrectionDocument {
    public enum ObserverCompatibility: Equatable {
        case standard, other, unspecified
    }

    static let photometricYKeyword = "ARGYLLSTUDIO_PHOTOMETRIC_Y_MATRIX"
    public let kind: CorrectionKind
    public let metadata: [String: String]
    public let matrix: [[Double]]?
    private let photometricYRow: SIMD3<Double>?
    public let sampleCount: Int
    public let spectralBands: Int?
    public var referenceSpectralGrid: NativeSpectralGrid? {
        metadata[NativeCorrelationChart.referenceGridKeyword].flatMap(NativeSpectralGrid.init(rawValue:))
    }
    public var referenceColorimetry: NativeCorrelationReferenceColorimetry? {
        metadata[NativeCorrelationReferenceColorimetry.keyword].flatMap(NativeCorrelationReferenceColorimetry.init(rawValue:))
    }
    public var referenceSlitFunctionID: String? { metadata[SlitFunction.keyword] }
    public var referencePatchProtocolID: String? { metadata[NativePatchProtocol.chartKeyword] }
    public var referenceObserverSHA256: String? { metadata[NativeObserver.hashKeyword] }

    public func matchesNativeObserver(_ observer: NativeObserver.Identity) -> Bool {
        if observer.isStandard { return nativeObserverCompatibility != .other }
        return requiresDirectUSB && metadata["OBSERVER"] == observer.id && referenceObserverSHA256 == observer.sha256
    }
    public let wavelengthRange: String?
    public let text: String
    public var title: String { metadata["DESCRIPTOR"] ?? kind.rawValue + " correction" }

    public var declaredInstrumentSerial: String? {
        guard let serial = metadata["INSTRUMENT_SERIAL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !serial.isEmpty else { return nil }
        return serial
    }

    public var requiresDirectUSB: Bool {
        guard kind == .ccmx else { return false }
        if let engine = metadata[ColorimeterMeasurementEngine.keyword] {
            return engine != ColorimeterMeasurementEngine.argyllCMS.rawValue
        }
        // Earlier native fits did not record the colorimeter's measurement engine.
        return metadata["ORIGINATOR"] == "ArgyllStudio native correlation"
    }

    public var nativeObserverCompatibility: ObserverCompatibility {
        let declared = Self.declaredObservers(in: metadata)
        if declared.contains(where: { !Self.isStandardObserver($0) }) { return .other }

        // Older ccxxmake files put the observer in a suffix on the instrument name.
        if let name = metadata["INSTRUMENT"],
           let suffix = TextMatch.first(#"\(([^()]*\bobserver\b[^()]*)"#, in: name) {
            return Self.isStandardObserver(suffix) ? .standard : .other
        }
        return declared.isEmpty ? .unspecified : .standard
    }

    static func declaredObservers(in metadata: [String: String]) -> [String] {
        ["OBSERVER", "CIE_OBSERVER"].compactMap { metadata[$0] }
    }

    static func isStandardObserver(_ text: String) -> Bool {
        switch text.lowercased().filter({ $0.isLetter || $0.isNumber }) {
        case "19312", "cie19312", "cie19312standard", "cie19312degree", "cie19312degreeobserver": return true
        default: return false
        }
    }

    public func validateNativeObserver(_ observer: NativeObserver.Identity) throws {
        guard matchesNativeObserver(observer) else {
            throw ArgumentError.invalid("The CCMX was fitted for a different observer or sensitivity table.")
        }
        guard observer.isStandard || photometricYRow != nil else {
            throw ArgumentError.invalid("This alternate-observer CCMX lacks a photometric luminance fit. Refit it in Corrections using the original paired .ti3 charts.")
        }
    }

    public func correctedReading(_ reading: NativeMeterReading, observer: NativeObserver = .standard) throws -> NativeMeterReading {
        guard let matrix, reading.spectrum.isEmpty else {
            throw ArgumentError.invalid("Native CCMX correction requires a colorimeter reading.")
        }
        try validateNativeObserver(observer.identity)
        let xyz = matrix.map { $0[0] * reading.x + $0[1] * reading.y + $0[2] * reading.z }
        let photometricY = observer.identity.isStandard ? nil : photometricYRow.map { dot($0, reading.xyz) }
        guard xyz.allSatisfy(\.isFinite), photometricY?.isFinite != false else {
            throw ArgumentError.invalid("The CCMX produced a nonfinite measurement.")
        }
        let reference = metadata["REFERENCE"]?.lowercased().filter(\.isLetter)
        let minimum = reference?.contains("ipro") == true ? max(0.2, reading.minimumChromaticityLuminance)
            : reading.minimumChromaticityLuminance
        return NativeMeterReading(x: xyz[0], y: xyz[1], z: xyz[2], spectrum: [],
                                 minimumChromaticityLuminance: minimum,
                                 observer: observer.identity.isStandard ? nil : observer.identity,
                                 referencePhotometricY: photometricY).recorded(with: reading.acquisition)
    }

    public init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (1...8_388_608).contains(values.fileSize ?? 0) else { throw ArgumentError.invalid("Choose a correction file smaller than 8 MB.") }
        guard let text = String(data: try Data(contentsOf: url), encoding: .utf8) else { throw ArgumentError.invalid("Correction files must be UTF-8 text.") }
        try self.init(text: text)
    }

    public init(text: String) throws {
        let table = try CGATSTable(text: text, signatures: ["CCMX", "CCSS"], context: "Correction file")
        guard let fields = table.metadata["NUMBER_OF_FIELDS"].flatMap(Int.init), (1...1000).contains(fields),
              table.fields.count == fields, Set(table.fields).count == fields,
              let sets = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), sets > 0,
              sets <= table.samples.count / fields, table.samples.count == sets * fields else {
            throw ArgumentError.invalid("Correction file fields or sample counts are inconsistent.")
        }
        let kind = CorrectionKind(rawValue: table.signature)!
        if let colorimetry = table.metadata[NativeCorrelationReferenceColorimetry.keyword] {
            guard kind == .ccmx, colorimetry == NativeCorrelationReferenceColorimetry.i1ProfilerModel.rawValue,
                  NativeCorrelationReferenceColorimetry.supportsModel(table.metadata),
                  table.metadata[Self.photometricYKeyword] == nil else {
                throw ArgumentError.invalid("The CCMX has incompatible i1Profiler reference metadata.")
            }
        }
        var matrix: [[Double]]?, photometricYRow: SIMD3<Double>?, bands: Int?, range: String?
        func numbers(at indices: [Int], row: Int) throws -> [Double] {
            try indices.map { column in
                guard let number = Double(table.samples[row * fields + column]), number.isFinite else { throw ArgumentError.invalid("Correction data must contain finite numbers.") }
                return number
            }
        }
        if kind == .ccmx {
            guard sets == 3 else { throw ArgumentError.invalid("A CCMX needs three matrix rows.") }
            let indices = ["XYZ_X", "XYZ_Y", "XYZ_Z"].compactMap { table.fields.firstIndex(of: $0) }
            guard indices.count == 3 else { throw ArgumentError.invalid("A CCMX needs XYZ_X, XYZ_Y and XYZ_Z matrix columns.") }
            matrix = try (0..<3).map { try numbers(at: indices, row: $0) }
            if let raw = table.metadata[Self.photometricYKeyword] {
                let fields = raw.split(whereSeparator: \.isWhitespace)
                let values = fields.compactMap { Double($0) }
                guard fields.count == 3, values.count == 3,
                      values.allSatisfy(\.isFinite), values.contains(where: { $0 != 0 }) else {
                    throw ArgumentError.invalid("The CCMX photometric luminance fit is invalid. It needs three finite coefficients with at least one nonzero value.")
                }
                photometricYRow = SIMD3(values[0], values[1], values[2])
            }
        } else {
            if let raw = table.metadata["SPECTRAL_NORM"] {
                guard let norm = Double(raw), norm.isFinite, norm > 0 else { throw ArgumentError.invalid("CCSS spectral normalization must be positive and finite.") }
            }
            guard let count = table.metadata["SPECTRAL_BANDS"].flatMap(Int.init), (4...601).contains(count),
                  let start = table.metadata["SPECTRAL_START_NM"].flatMap(Double.init), start.isFinite, start >= 100,
                  let end = table.metadata["SPECTRAL_END_NM"].flatMap(Double.init), end.isFinite, end <= 2500, end > start else { throw ArgumentError.invalid("CCSS spectral metadata is missing or invalid.") }
            let indices = (0..<count).compactMap { band in
                table.fields.firstIndex(of: String(format: "SPEC_%03d", Int(start + Double(band) * (end - start) / Double(count - 1) + 0.5)))
            }
            guard indices.count == count, Set(indices).count == count else { throw ArgumentError.invalid("CCSS spectral columns are missing or duplicated.") }
            for row in 0..<sets { _ = try numbers(at: indices, row: row) }
            bands = count; range = "\(Int(start))–\(Int(end)) nm"
        }
        self.kind = kind; self.metadata = table.metadata; self.matrix = matrix; self.sampleCount = sets
        self.photometricYRow = photometricYRow
        self.spectralBands = bands; self.wavelengthRange = range; self.text = text
    }
}

/// Read only ccxxmake's explicit completion markers, never patch counts or calibration messages.
public struct CorrectionProgress: Equatable {
    public let referenceMeasured: Bool
    public let colorimeterMeasured: Bool
    public let selectedInstrument: DeviceChoice?
    public let instrumentChoices: [DeviceChoice]

    public init(output: String = "", previous: CorrectionProgress? = nil) {
        referenceMeasured = previous?.referenceMeasured == true || output.contains("[Got spectrometer readings]")
        colorimeterMeasured = previous?.colorimeterMeasured == true || output.contains("[Got colorimeter readings]")
        let lines = output.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        selectedInstrument = lines.reversed().compactMap { line -> DeviceChoice? in
            guard let match = TextMatch.groups(#"^1\) Select an instrument, Currently (\d+) \(\s*'(.+)'\s*\)$"#, in: line),
                  let id = Int(match[0]) else { return nil }
            return DeviceChoice(id: id, name: match[1])
        }.first ?? previous?.selectedInstrument
        var choices: [DeviceChoice] = []
        if let last = lines.last, TextMatch.first(#"^Select device 1 - (\d+):$"#, in: last) != nil {
            for line in lines.dropLast().reversed() {
                guard let match = TextMatch.groups(#"^(\d+)\s*=\s*'(.+)'(.*)$"#, in: line), let id = Int(match[0]) else { break }
                // ccxxmake's instrument menu consumes one character, without Return.
                if (1...9).contains(id), !match[2].contains("Disabled") { choices.append(DeviceChoice(id: id, name: match[1])) }
            }
        }
        instrumentChoices = choices.reversed()
    }
}

public enum CorrectionMenu {
    public static func awaitsScreenPlacement(in output: String) -> Bool {
        let pattern = #"(?im)^\s*(?:Calibration: )?Place (?:the )?instrument (?:back )?on (?:the )?test window\.\s+Hit (?:Esc or Q to give up, )?any (?:other )?key to continue(?::|,\s+or hit Esc or Q to abort:)\s*\z"#
        return output.range(of: pattern, options: .regularExpression) != nil
    }

    public static func isReady(in output: String) -> Bool {
        let lines = output.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return lines.last?.trimmingCharacters(in: .whitespaces) == "4) Exit"
            && lines.suffix(8).contains(where: { $0.contains("Press 1 .. 4:") })
    }
    public static func canSave(in output: String) -> Bool {
        guard isReady(in: output) else { return false }
        return output.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { $0.hasPrefix("3) ") }).map { !$0.contains("[") } ?? false
    }
}
