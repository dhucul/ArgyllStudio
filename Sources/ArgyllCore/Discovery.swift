import Foundation

public struct DeviceChoice: Identifiable, Equatable {
    public let id: Int
    public let name: String
    public init(id: Int, name: String) { self.id = id; self.name = name }
}

public struct Discovery {
    public var version = "Unknown version"
    public var displays: [DeviceChoice] = []
    public var instruments: [DeviceChoice] = []
    public init(help: String) {
        if let value = TextMatch.first(#"Version\s+([\d.]+)"#, in: help) { version = value }
        var section = ""
        for raw in help.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-d n") { section = "display"; continue }
            if line.hasPrefix("-c ") { section = "instrument"; continue }
            if line.hasPrefix("-") { section = ""; continue }
            if let match = TextMatch.groups(#"^(\d+)\s*=\s*(.+)$"#, in: line), let id = Int(match[0]) {
                let device = DeviceChoice(id: id, name: match[1].trimmingCharacters(in: CharacterSet(charactersIn: "'\"")))
                if section == "display" { displays.append(device) }
                if section == "instrument" { instruments.append(device) }
            }
        }
    }
    public var preferredInstrument: Int? {
        instruments.first(where: { $0.name.localizedCaseInsensitiveContains("pro3") || $0.name.localizedCaseInsensitiveContains("pro 3") })?.id
        ?? instruments.first(where: { $0.name.localizedCaseInsensitiveContains("usb") })?.id
    }
}

public enum ToolLocator {
    public static let requiredTools: [ArgyllTool] = [.dispcal, .dispread, .dispwin, .spotread, .targen, .colprof]
    public static let standardDirectories = [
        "/opt/homebrew/bin", "/usr/local/bin",
        "/opt/homebrew/opt/argyll-cms/bin", "/usr/local/opt/argyll-cms/bin"
    ]
    public static func directory(preferred: String = "") -> URL? {
        directory(candidates: [preferred] + standardDirectories + (ProcessInfo.processInfo.environment["PATH"] ?? "").components(separatedBy: ":"))
    }
    public static func directory(candidates: [String]) -> URL? {
        candidates.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .first { directory in requiredTools.allSatisfy { tool in
                isExecutable(directory.appendingPathComponent(tool.rawValue))
            } }
    }
    public static func available(in directory: URL) -> [ArgyllTool] {
        ArgyllTool.allCases.filter { isExecutable(directory.appendingPathComponent($0.rawValue)) }
    }

    public static func isExecutable(_ url: URL) -> Bool {
        let target = url.resolvingSymlinksInPath()
        return (try? target.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            && FileManager.default.isExecutableFile(atPath: target.path)
    }

    public static func homebrewVersion(in directory: URL) -> String? {
        let executable = directory.appendingPathComponent(ArgyllTool.dispcal.rawValue)
        guard isExecutable(executable) else { return nil }
        let bin = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let keg = bin.deletingLastPathComponent()
        let formula = keg.deletingLastPathComponent()
        guard bin.lastPathComponent == "bin", formula.lastPathComponent == "argyll-cms",
              formula.deletingLastPathComponent().lastPathComponent == "Cellar" else { return nil }
        return TextMatch.first(#"^([0-9]+(?:\.[0-9]+)+(?:_[0-9]+)?)$"#, in: keg.lastPathComponent)
    }
}

public enum TextMatch {
    public static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { i in
            Range(match.range(at: i), in: text).map { String(text[$0]) } ?? ""
        }
    }
    public static func first(_ pattern: String, in text: String) -> String? { groups(pattern, in: text)?.first }
}

package enum DirectInstrument: String, CaseIterable, Sendable {
    case spectrometer = "X-Rite i1Pro3 Plus"
    case colorimeter = "X-Rite i1Display Pro"
    case displayPlusHL = "Calibrite Display Plus HL"

    package var isColorimeter: Bool { self != .spectrometer }

    package var displayLuminanceRange: ClosedRange<Double>? {
        self == .spectrometer ? NativeI1Pro3Plus.displayLuminanceRange : nil
    }
}

package struct DirectWhiteConditions: Codable, Equatable {
    package let display: String
    package let preset: String
    package let profile: String
    package let gamma: String?
    package let bypass: Bool
    package let serial: String?
    package let grid: NativeSpectralGrid?
    package let exposure: NativeDisplayExposure?
    package let slit: String?
    package let correction: String?
    package let patchProtocol: String
    package let photometricY: Double
    package let tileCalibration: UUID?
    package let wavelengthShift: Double?

    package init(display: String, preset: String, profile: String, gamma: String?, bypass: Bool,
                 serial: String?, grid: NativeSpectralGrid?, exposure: NativeDisplayExposure?,
                 slit: String?, correction: String?, sample: NativeMeterReading,
                 presentation: DirectPatchProtocol = .legacy) {
        self.display = display
        self.preset = preset
        self.profile = profile
        self.gamma = gamma
        self.bypass = bypass
        self.serial = serial
        self.grid = grid
        self.exposure = exposure
        self.slit = slit
        self.correction = correction
        patchProtocol = presentation.id
        photometricY = sample.photometricY
        if case .spectrometer(let id, let shift, _, _, _, _, _, _, _, _) = sample.acquisition {
            tileCalibration = id
            wavelengthShift = shift
        } else {
            tileCalibration = nil
            wavelengthShift = nil
        }
    }
}

public struct WhiteReading: Identifiable, Codable, Equatable {
    public var id = UUID()
    public var date = Date()
    public var luminance: Double
    public var x: Double
    public var y: Double
    public var cct: Double?
    public private(set) var i1ProfilerComparison: I1ProfilerWhiteComparison?
    public var source: String
    public var method: String?
    public var greyscalePercent: Int?
    public var greyscaleSequenceID: UUID?
    public var observer: String?
    public var observerName: String?
    public var observerSHA256: String?
    public var instrumentName: String?
    public var chromaticityReliable: Bool?
    // A missing flag means that limit was not checked for this reading.
    public private(set) var isBelowMeterLuminanceRange: Bool?
    public private(set) var isAboveMeterLuminanceRange: Bool?
    public var d65DeltaUVPrime: Double?
    // An empty path records a session run without a correction option.
    public var correctionPath: String?
    package var spectroKitEDR: String?
    // Only present for actual full-scale, neutral Direct USB measurements.
    // Older records cannot establish these conditions from their method labels.
    package var directWhite: DirectWhiteConditions?
    // Older versions only saved a protocol alongside full-white readings.
    package var patchProtocolID: String?
    package var recordedPatch: DirectPatchProtocol? {
        (directWhite?.patchProtocol ?? patchProtocolID).flatMap(DirectPatchProtocol.init(id:))
    }

    public var luminanceUnit: String { observer == "1931_2" ? "cd/m²" : observer == nil ? "Y · observer unrecorded" : "Y · selected CMF" }
    public var uvPrime: SIMD2<Double>? { chromaticityReliable == false ? nil : Chromaticity.uvPrime(x: x, y: y) }
    public var uv1960: SIMD2<Double>? { chromaticityReliable == false ? nil : Chromaticity.uv1960(x: x, y: y) }
    public var mcCamyCCT: Double? { uvPrime == nil ? nil : Chromaticity.mcCamyCCT(x: x, y: y) }
    public var observerDescription: String { observerName ?? observer ?? "Observer not recorded" }
    public var correctionDescription: String {
        if let spectroKitEDR { return "SpectroKit EDR · " + spectroKitEDR }
        guard let correctionPath else { return "Correction not recorded" }
        guard !correctionPath.isEmpty else { return "No correction selected" }
        let status = method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true ? "CCMX applied" : "Correction selected"
        return status + " · " + URL(fileURLWithPath: correctionPath).lastPathComponent
    }

    package mutating func restoreDirectMeterRange() {
        guard method?.hasPrefix(DisplayMeasurementMode.direct.rawValue) == true,
              let instrumentName, let meter = DirectInstrument(rawValue: instrumentName) else { return }
        guard let range = meter.displayLuminanceRange else {
            // Earlier builds used the reference instrument's colour floor for corrected meters.
            isBelowMeterLuminanceRange = nil
            return
        }
        // Legacy history lacks photometric Y when a different observer was selected.
        if isBelowMeterLuminanceRange == nil, observer == "1931_2", luminance.isFinite {
            isBelowMeterLuminanceRange = luminance < range.lowerBound
        }
    }

    public static func csv(_ readings: [WhiteReading]) -> String {
        let formatter = ISO8601DateFormatter()
        func cell(_ value: String) -> String {
            value.rangeOfCharacter(from: CharacterSet(charactersIn: ",\n\r\"")) != nil ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
        }
        let includePatch = readings.contains { $0.recordedPatch != nil }
        let includeLevel = readings.contains { $0.greyscalePercent != nil }
        let includeBelow = includeLevel || readings.contains { $0.isBelowMeterLuminanceRange == true }
        let header = "Time,Method,Observer,Observer SHA-256,Y,Y unit,x,y,CCT K,Instrument,Correction selection,Correction file,u (1960),v (1960),u′,v′,D65 Δu′v′,McCamy estimate K,Over range" + (includeBelow ? ",Below range" : "")
            + (includePatch ? ",Patch area %,Settling ms" : "")
            + (includeLevel ? ",Greyscale %\n" : "\n")
        return header + readings.map { reading in
            let original = [formatter.string(from: reading.date), reading.method ?? "Spot measurement", reading.observerDescription,
             reading.observerSHA256 ?? "", String(reading.luminance), reading.luminanceUnit,
             reading.chromaticityReliable == false ? "" : String(reading.x), reading.chromaticityReliable == false ? "" : String(reading.y),
             reading.cct.map { String($0) } ?? "", reading.instrumentName ?? "", reading.correctionDescription,
             reading.correctionPath ?? ""]
            let uv = reading.uv1960
            let prime = reading.uvPrime
            let approximateCCT = reading.cct.flatMap { _ in reading.mcCamyCCT }
            let derived = [uv?.x, uv?.y, prime?.x, prime?.y, reading.d65DeltaUVPrime, approximateCCT]
            let overRange = reading.isAboveMeterLuminanceRange.map { $0 ? "Yes" : "No" } ?? ""
            let belowRange = reading.isBelowMeterLuminanceRange.map { $0 ? "Yes" : "No" } ?? ""
            var level = includeBelow ? [belowRange] : []
            if includePatch {
                let patch = reading.recordedPatch
                level.append(patch.map { String($0.area.rawValue) } ?? "")
                level.append(patch.map { String($0.delay.rawValue) } ?? "")
            }
            if includeLevel { level.append(reading.greyscalePercent.map(String.init) ?? "") }
            let columns = original + derived.map { $0.map { String($0) } ?? "" } + [overRange] + level
            return columns.map(cell).joined(separator: ",")
        }.joined(separator: "\n")
    }

    public init(native reading: NativeMeterReading, instrument: String, observer selected: NativeObserver = .standard,
                meterLuminanceMaximum: Double? = nil, calibrationCurvesBypassed: Bool = false) {
        luminance = reading.y
        if reading.photometricY.isFinite {
            // Observer-weighted Y can differ from the photometric value used by the meter.
            // A CCMX can restrict colour reporting independently of the measuring instrument.
            if let range = DirectInstrument(rawValue: instrument)?.displayLuminanceRange {
                isBelowMeterLuminanceRange = reading.photometricY < range.lowerBound
            }
            isAboveMeterLuminanceRange = meterLuminanceMaximum.map { reading.photometricY > $0 }
        }
        let chromaticity = isAboveMeterLuminanceRange == true ? nil : reading.chromaticity
        x = chromaticity?.x ?? 0
        y = chromaticity?.y ?? 0
        cct = chromaticity.flatMap(selected.temperature)
        i1ProfilerComparison = I1ProfilerWhiteComparison(reading: reading, directCCT: cct)
        if let chromaticity {
            let target = selected.identity.isStandard ? SIMD2(0.3127, 0.3290) : (try? selected.whiteChromaticity(.d65))
            d65DeltaUVPrime = target.flatMap { Chromaticity.deltaUVPrime(chromaticity, $0) }
        }
        chromaticityReliable = chromaticity != nil
        source = "Direct USB · " + instrument
        method = reading.spectralGrid == .fine ? "Direct USB · 3.33 nm" : DisplayMeasurementMode.direct.rawValue
        if calibrationCurvesBypassed { method? += " · Curves bypassed" }
        let identity = reading.observer ?? selected.identity
        observer = identity.id
        observerName = identity.name
        observerSHA256 = identity.sha256
        instrumentName = instrument
        correctionPath = ""
    }
    public static func temperature(in output: String) -> Double? {
        let pattern = #"(?:\bCCT|Correlated\s+color\s+temperature)\s*[:=]\s*([-+]?\d*\.?\d+(?:[eE][-+]?\d+)?)(?=K?($|[\s,]))"#
        guard let value = TextMatch.first(pattern, in: output).flatMap(Double.init), value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func validWhite(_ luminance: Double, x: Double, y: Double, observer: String) -> Bool {
        guard luminance.isFinite, x.isFinite, y.isFinite else { return false }
        guard observer == "1931_2" else { return true }
        return luminance >= 0 && x >= 0 && y >= 0 && x + y <= 1 && (luminance == 0 || y > 0)
    }

    public init?(output: String, observer: String? = nil) {
        let number = #"([-+]?\d*\.?\d+(?:[eE][-+]?\d+)?)"#
        // spotread -e -x prints absolute Y followed by chromaticity x and y.
        guard let values = TextMatch.groups(#"\bYxy(?:\s*[:=]\s*|\s+)"# + number + "\\s+" + number + "\\s+" + number + #"(?=$|[\s,])"#, in: output),
              let luminance = Double(values[0]), let x = Double(values[1]), let y = Double(values[2]),
              Self.validWhite(luminance, x: x, y: y, observer: observer ?? "1931_2") else { return nil }
        self.observer = observer
        self.luminance = luminance; self.x = x; self.y = y
        self.cct = Self.temperature(in: output)
        self.source = output
    }
    public init?(reportOutput: String, method: String, observer: String? = nil) {
        let number = #"([-+]?\d*\.?\d+(?:[eE][-+]?\d+)?)"#
        // Restrict all fields to one response, even if neither fragment
        // contains duplicate white fields.
        let heading = #"(?im)^[ \t]*(?:Uncalibrated|Calibrated|Current)[ \t]+response[ \t]*:"#
        var block = reportOutput[...]
        if let start = reportOutput.range(of: heading, options: .regularExpression) {
            block = reportOutput[start.upperBound...]
            guard block.range(of: heading, options: .regularExpression) == nil else { return nil }
        }
        let body = String(block)
        // Never combine the first level, coordinates and CCT from separate reports.
        for field in [#"level\b"#, #"chromaticity[ \t]+coordinates\b"#,
                      #"Correlated[ \t]+Color[ \t]+Temperature\b"#] {
            let pattern = #"(?im)^[ \t]*White[ \t]+"# + field
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  regex.numberOfMatches(in: body, range: NSRange(body.startIndex..., in: body)) <= 1
            else { return nil }
        }
        guard let white = TextMatch.first(#"(?m)^[ \t]*White[ \t]+level[ \t]*=[ \t]*"# + number + #"(?=$|[\s,])"#, in: body).flatMap(Double.init),
              let xy = TextMatch.groups(#"(?m)^[ \t]*White[ \t]+chromaticity[ \t]+coordinates[ \t]+"# + number + #"[ \t]*,[ \t]*"# + number + #"(?=$|[\s,])"#, in: body),
              let x = Double(xy[0]), let y = Double(xy[1]),
              Self.validWhite(white, x: x, y: y, observer: observer ?? "1931_2") else { return nil }
        self.observer = observer
        self.luminance = white; self.x = x; self.y = y
        self.cct = TextMatch.first(#"(?m)^[ \t]*White[ \t]+Correlated[ \t]+Color[ \t]+Temperature[ \t]*=[ \t]*"# + number + #"(?=K?($|[\s,]))"#, in: body)
            .flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.source = reportOutput; self.method = method
    }
}

public enum OutputParser {
    /// Only parse the latest spot result, so a second measurement cannot reuse an old CCT.
    public static func latestWhite(in text: String) -> WhiteReading? {
        let ranges = text.ranges(of: "Result is", options: .caseInsensitive)
        let start = ranges.last?.lowerBound ?? text.startIndex
        let result = text[start...]
        let end = result.range(of: #"\b(?:reference|ref)\b"#, options: [.regularExpression, .caseInsensitive])?.lowerBound
        return WhiteReading(output: String(result[..<(end ?? result.endIndex)]))
    }
    public static func progress(in text: String) -> Double? {
        let pattern = #"\b(?:patch|sample)\s+(\d+)(?:\s+of\s+|\s*/\s*)(\d+)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let a = Range(match.range(at: 1), in: text), let b = Range(match.range(at: 2), in: text),
              let current = Double(text[a]), let total = Double(text[b]), total > 0 else { return nil }
        return min(1, max(0, current / total))
    }

    public static func awaitingInput(in output: String) -> Bool {
        let lines = output.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: .newlines)
        let tail = lines.suffix(4).joined(separator: " ").lowercased()
        guard let last = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.lowercased() else { return false }
        let promptTerms = ["hit any key", "press any key", "press a key", "hit esc", "or q to quit", "or hit esc", "key to continue", "key to take", "any other key", "hit return", "press return", "select one", "enter choice", "4) exit", "not saved yet, are you sure", "7) exit", "7) continue", "8) exit"]
        return promptTerms.contains { last.contains($0) }
            || ((last.hasSuffix(":") || last.hasSuffix(">")) && (tail.contains("hit any key") || tail.contains("press any key") || tail.contains("select")))
    }
}

private extension String {
    func ranges(of search: String, options: String.CompareOptions) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = [], index = startIndex
        while index < endIndex, let range = range(of: search, options: options, range: index..<endIndex) {
            ranges.append(range); index = range.upperBound
        }
        return ranges
    }
}
