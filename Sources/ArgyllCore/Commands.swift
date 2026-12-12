import Foundation

public enum ArgyllTool: String, CaseIterable, Identifiable, Codable {
    case dispcal, dispread, dispwin, spotread, targen, printtarg, chartread, colprof, ccxxmake
    case applycal, iccvcgt, collink, profcheck, invprofcheck, colverify
    case iccdump, iccgamut, viewgam, icclu, xicclu, extracticc, extractttag
    case synthcal, spec2cie, specplot, oeminst
    public var id: String { rawValue }
    public var summary: String {
        switch self {
        case .dispcal: return "Calibrate a monitor and create a quick ICC profile"
        case .dispread: return "Measure a monitor profiling target"
        case .dispwin: return "Display patches, load calibration, and install profiles"
        case .spotread: return "Measure white point, luminance, and individual colours"
        case .targen: return "Generate RGB profiling test patches"
        case .printtarg: return "Lay out a printable test chart"
        case .chartread: return "Measure a printed test chart by strip or spot"
        case .colprof: return "Build an ICC profile from measurements"
        case .ccxxmake: return "Create colorimeter corrections"
        case .applycal: return "Apply calibration to an ICC profile"
        case .iccvcgt: return "Extract or insert video calibration curves"
        case .collink: return "Create device links and video 3D LUTs"
        case .profcheck, .invprofcheck: return "Check profile accuracy against measurement data"
        case .colverify: return "Compare colour measurement sets"
        case .iccdump: return "Inspect ICC profile tags"
        case .iccgamut: return "Extract an ICC profile’s colour gamut"
        case .viewgam: return "View and compare colour gamuts"
        case .icclu, .xicclu: return "Look up colour values through a profile"
        case .extracticc: return "Extract an embedded ICC profile"
        case .extractttag: return "Extract embedded TIFF tags"
        case .synthcal: return "Create synthetic calibration curves"
        case .spec2cie: return "Convert spectral data to CIE values"
        case .specplot: return "Plot spectral data"
        case .oeminst: return "Import instrument support data"
        }
    }
    public var documentationURL: URL { URL(string: "https://www.argyllcms.com/doc/\(rawValue).html")! }
}

public enum ArgumentError: LocalizedError, Equatable {
    case unmatchedQuote, trailingEscape, invalid(String)
    public var errorDescription: String? {
        switch self {
        case .unmatchedQuote: return "Close the quotation mark in the arguments."
        case .trailingEscape: return "The arguments end with an unfinished backslash escape."
        case .invalid(let message): return message
        }
    }
}

/// Shell-style quoting for argv only. There is deliberately no shell evaluation.
public enum Arguments {
    public static func parse(_ text: String) throws -> [String] {
        var result: [String] = [], token = "", quote: Character?, escaped = false, started = false
        for character in text {
            if escaped { token.append(character); escaped = false; started = true; continue }
            if character == "\\", quote != "'" { escaped = true; started = true; continue }
            if let current = quote {
                if character == current { quote = nil } else { token.append(character) }
                continue
            }
            if character == "\"" || character == "'" { quote = character; started = true }
            else if character.isWhitespace {
                if started { result.append(token); token = ""; started = false }
            } else { token.append(character); started = true }
        }
        if escaped { throw ArgumentError.trailingEscape }
        if quote != nil { throw ArgumentError.unmatchedQuote }
        if started { result.append(token) }
        return result
    }
    public static func render(_ args: [String]) -> String {
        args.map { value in
            if !value.isEmpty && value.allSatisfy({ $0.isLetter || $0.isNumber || "-_=.,/:+?".contains($0) }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

public struct Command: Equatable {
    public var tool: ArgyllTool
    public var arguments: [String]
    public var title: String
    public var expectedFiles: [String]
    public init(_ tool: ArgyllTool, _ arguments: [String], title: String, expectedFiles: [String] = []) {
        self.tool = tool; self.arguments = arguments; self.title = title; self.expectedFiles = expectedFiles
    }
    public var preview: String { Arguments.render([tool.rawValue] + arguments) }
    public var isHelpRequest: Bool { arguments.contains("-?") || ([ArgyllTool.targen, .ccxxmake].contains(tool) && arguments.contains("-??")) }
}

public enum DisplayMeasurementMode: String, CaseIterable, Identifiable {
    case native = "Native display · -R"
    case calibrated = "Current calibration · -r"
    case spot = "Spot measurement"
    case direct = "Direct USB"
    public var id: String { rawValue }
    public var tool: ArgyllTool { self == .spot ? .spotread : .dispcal }
    public var detail: String {
        switch self {
        case .native: return "dispcal -R -v shows its own monitor patches and reports white brightness, chromaticity, colour temperature, black level, and gamma. It measures the native response with calibration bypassed."
        case .calibrated: return "dispcal -r -v shows its own monitor patches and reports the response with the currently loaded calibration applied."
        case .spot: return "spotread -v -e -x -T takes repeatable spot readings. An optional dispwin white patch uses the current calibration. This is a separate measurement method."
        case .direct: return "Measures screen emission over USB using the selected observer. The test patch uses the current calibration unless you select curve bypass."
        }
    }
}

public enum GuidedArguments {
    /// Keep named controls authoritative; the Command lab retains unrestricted argv access.
    public static func parse(_ text: String, tool: ArgyllTool, managed: Set<Character>) throws -> [String] {
        let arguments = try Arguments.parse(text)
        for argument in arguments where argument.hasPrefix("-") && argument.count > 1 {
            let flag = argument[argument.index(after: argument.startIndex)]
            if managed.contains(flag) {
                throw ArgumentError.invalid("\(tool.rawValue) -\(flag) is managed by this screen's controls. Change the matching control, or use Command lab for unrestricted arguments.")
            }
        }
        return arguments
    }
}

public enum Workflow: String, CaseIterable, Identifiable, Codable {
    case quick = "Quick profile", detailed = "Detailed profile", calibration = "Calibration only"
    public var id: String { rawValue }
    public var detail: String {
        switch self {
        case .quick: return "Calibrate and build a matrix profile in one pass."
        case .detailed: return "Calibrate, measure an RGB target, then build an ICC profile."
        case .calibration: return "Create calibration curves without creating a profile."
        }
    }
}

public struct CalibrationSettings: Codable {
    public var name = "My Monitor"
    public var display = 1
    public var instrument = 1
    public var whitePoint = "6500"
    public var i1ProfilerWhitePoint: I1ProfilerWhitePoint?
    public var luminance = "120"
    public var toneCurve = "2.2"
    public var quality = "m"
    public var profileAlgorithm = "s"
    public var patches = 175
    public var workflow: Workflow = .quick
    public var adjustControls = true
    public var highResolution = false
    public var blackBackground = false
    public var videoRange = false
    public var spectral = true
    public var drift = ""
    public var observer = "1931_2"
    public var appleObserver: ObserverFile?
    public var customObserver: ObserverFile?
    public var displayType = ""
    public var correction = ""
    public var patchScale = 1.0
    public var calibrationExtra = ""
    public var targetExtra = ""
    public var readingExtra = ""
    public var profileExtra = ""
    public init() {}

    public func validate() throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ArgumentError.invalid("Enter a profile name.") }
        try validateDevices(maximumInstrumentPort: 50)
        if let i1ProfilerWhitePoint {
            if i1ProfilerWhitePoint.calibrationChromaticity != nil, CIEObserver.commandValue(observer) != "1931_2" {
                throw ArgumentError.invalid("Select CIE 1931 2° to use an i1Profiler chromaticity target.")
            }
        } else if !whitePoint.isEmpty, !(Double(whitePoint).map { (3000...15000).contains($0) } ?? false) {
            throw ArgumentError.invalid("White point must be 3000–15000 K, or choose Native.")
        }
        if !luminance.isEmpty, let value = Double(luminance), value > 0, value <= 10000 {} else if !luminance.isEmpty {
            throw ArgumentError.invalid("Brightness must be a positive value in cd/m², or choose Native.")
        }
        guard (32...10000).contains(patches) else { throw ArgumentError.invalid("Choose 32–10000 profiling patches.") }
        _ = try calibrationExtras()
        if workflow == .detailed {
            _ = try targetExtras(); _ = try readingExtras(); _ = try profileExtras()
        }
    }

    public var selectedObserverFile: ObserverFile? {
        observer == ObserverFile.appleSelection ? appleObserver : observer == ObserverFile.customSelection ? customObserver : nil
    }
    public var observerLabel: String {
        if observer == ObserverFile.appleSelection { return appleObserver == nil ? "Apple CMF 2026 · data required" : "Apple CMF 2026 · imported data" }
        if observer == ObserverFile.customSelection { return "Custom CMF · \(customObserver?.originalName ?? "not imported")" }
        return CIEObserver(rawValue: CIEObserver.commandValue(observer))?.title ?? URL(fileURLWithPath: observer).lastPathComponent
    }
    public func observerArgument() throws -> String {
        if [ObserverFile.appleSelection, ObserverFile.customSelection].contains(observer) {
            guard let file = selectedObserverFile else {
                throw ArgumentError.invalid(observer == ObserverFile.appleSelection
                    ? "Apple CMF 2026 data is not installed. Import the actual X/Y/Z sensitivity curves supplied by Apple or your vendor. D65 coordinates alone are not an observer."
                    : "Import a custom CMF data file before measuring.")
            }
            try file.validate()
            return file.path
        }
        return CIEObserver.commandValue(observer)
    }
    public var instrumentArguments: [String] { get throws {
        var args = ["-c\(instrument)", "-Q", try observerArgument()]
        if !displayType.isEmpty { args += ["-y", displayType] }
        if highResolution { args.append("-H") }
        if !correction.isEmpty { args += ["-X", correction] }
        return args
    } }
    public var displayArguments: [String] {
        var args = ["-d\(display)", "-P", "0.5,0.5,\(String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), patchScale))"]
        if blackBackground { args.append("-F") }
        if videoRange { args.append("-E") }
        return args
    }

    public func plan(base: String) throws -> [Command] {
        try validate()
        var args = try ["-v"] + displayArguments + instrumentArguments + ["-q\(quality)"]
        if let i1ProfilerWhitePoint {
            if let xy = i1ProfilerWhitePoint.calibrationChromaticity {
                args.append(String(format: "-w%.9f,%.9f", locale: Locale(identifier: "en_US_POSIX"), xy.x, xy.y))
            }
        } else if !whitePoint.isEmpty { args.append("-t\(whitePoint)") }
        if !luminance.isEmpty { args.append("-b\(luminance)") }
        if toneCurve == "bt1886" { args += ["-G2.4", "-f0"] } else { args.append("-g\(toneCurve)") }
        if !adjustControls { args.append("-m") }
        if !drift.isEmpty { args.append("-I\(drift)") }
        if workflow == .quick { args += ["-o", "\(base).icc", "-O", name] }
        args += try calibrationExtras()
        args.append(base)
        var plan = [Command(.dispcal, args, title: "Calibrate display", expectedFiles: ["\(base).cal"] + (workflow == .quick ? ["\(base).icc"] : []))]
        if workflow == .detailed {
            plan.append(Command(.targen, ["-v", "-d3", "-g16", "-f\(patches)"] + (try targetExtras()) + [base], title: "Generate RGB patches", expectedFiles: ["\(base).ti1"]))
            var read = try ["-v"] + displayArguments + instrumentArguments + ["-k", "\(base).cal"]
            if spectral { read.append("-s") }
            if !drift.isEmpty { read.append("-I\(drift)") }
            read += try readingExtras()
            plan.append(Command(.dispread, read + [base], title: "Measure profiling patches", expectedFiles: ["\(base).ti3"]))
            plan.append(Command(.colprof, ["-v", "-q\(quality)", "-a\(profileAlgorithm)", "-D", name] + (try profileExtras()) + [base], title: "Build ICC profile", expectedFiles: ["\(base).icc"]))
        }
        return plan
    }
    public func whiteMeasurement(extra: String) throws -> Command {
        try validateDevices(maximumInstrumentPort: 40)
        guard CIEObserver.commandValue(observer) != CIEObserver.corrected1964.rawValue else {
            throw ArgumentError.invalid("spotread 3.5.0 does not support 1964_10c. Choose a different observer or use a display report.")
        }
        return Command(.spotread, try ["-v", "-e", "-x", "-T"] + instrumentArguments + (try GuidedArguments.parse(extra, tool: .spotread, managed: ["v", "c", "Q", "y", "X", "H"])), title: "Spot measurement · spotread")
    }
    public func whitePatch() -> Command {
        // Manual stepping holds the single white patch until stopped, without the
        // automatic mode's subsequent video-LUT darkening/lightening tests.
        Command(.dispwin, displayArguments + ["-m", "-C", "1,1,1"], title: "White measurement patch")
    }
    public func report(raw: Bool, extra: String = "") throws -> Command {
        try validateDevices(maximumInstrumentPort: 50)
        var args = try [raw ? "-R" : "-r", "-v"] + displayArguments + instrumentArguments
        if !drift.isEmpty { args.append("-I\(drift)") }
        args += try GuidedArguments.parse(extra, tool: .dispcal, managed: ["v", "R", "r", "d", "c", "Q", "y", "X", "H", "P", "F", "E", "I", "o", "O", "u", "z"])
        return Command(.dispcal, args, title: raw ? "Native display report · dispcal -R" : "Current calibration report · dispcal -r")
    }

    private func calibrationExtras() throws -> [String] {
        var managed: Set<Character> = ["v", "d", "c", "Q", "y", "X", "H", "P", "F", "E", "q", "t", "T", "w", "b", "g", "G", "I", "m", "o", "O", "r", "R", "z", "u"]
        if toneCurve == "bt1886" { managed.insert("f") }
        return try GuidedArguments.parse(calibrationExtra, tool: .dispcal, managed: managed)
    }
    private func targetExtras() throws -> [String] {
        try GuidedArguments.parse(targetExtra, tool: .targen, managed: ["v", "d", "g", "f"])
    }
    private func readingExtras() throws -> [String] {
        try GuidedArguments.parse(readingExtra, tool: .dispread, managed: ["v", "d", "c", "Q", "y", "X", "H", "P", "F", "E", "k", "K", "s", "I"])
    }
    private func profileExtras() throws -> [String] {
        try GuidedArguments.parse(profileExtra, tool: .colprof, managed: ["v", "q", "a", "D", "O"])
    }
    private func validateDevices(maximumInstrumentPort: Int) throws {
        _ = try observerArgument()
        guard display >= 1 else { throw ArgumentError.invalid("Display numbers start at 1.") }
        guard (1...maximumInstrumentPort).contains(instrument) else {
            throw ArgumentError.invalid("This tool accepts instrument ports 1–\(maximumInstrumentPort). Select a port from the discovered instrument list. dispcal and dispread accept up to 50; spotread accepts up to 40 in ArgyllCMS 3.5.0.")
        }
    }
}
