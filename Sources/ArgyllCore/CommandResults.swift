import Foundation

/// Whether spotread's effective arguments still describe absolute emissive Yxy.
/// Other modes remain available in the console, without creating mislabeled readings.
public struct SpotreadReadoutPolicy: Equatable {
    public let notice: String?
    public var supportsAbsoluteReadout: Bool { notice == nil }

    public init(arguments: [String]) {
        var absoluteEmission = false, yxy = false, reflectiveReference = false
        var index = 0
        let requiredParameters: Set<Character> = ["c", "y", "I", "i", "Q", "F", "E", "A", "X", "R", "Y", "W"]
        while index < arguments.count {
            let argument = arguments[index]
            // Argyll stops option processing at the first positional argument.
            guard argument.hasPrefix("-"), argument.count > 1 else { break }
            let flag = argument[argument.index(after: argument.startIndex)]
            let modifier = String(argument.dropFirst(2))
            switch flag {
            case "e", "p": absoluteEmission = modifier.isEmpty
            case "a", "f", "t": absoluteEmission = false
            case "r":
                absoluteEmission = false
                if modifier.lowercased().hasPrefix("w") { reflectiveReference = true }
            case "x": yxy = true
            case "h", "u": yxy = false
            default: break
            }
            // Do not mistake option parameters, correction paths, or a logfile for flags.
            if modifier.isEmpty, index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                let next = arguments[index + 1]
                if requiredParameters.contains(flag) || flag == "O"
                    || ((flag == "D" || flag == "K") && next.first?.isNumber == true) {
                    index += 1
                }
            }
            index += 1
        }
        if !absoluteEmission || reflectiveReference {
            notice = "Absolute monitor readout is unavailable for this measurement mode. Read the complete results and their units in the session console; these values are not saved as cd/m² readings."
        } else if !yxy {
            notice = "Absolute monitor readout requires Yxy output (-x). The selected output format remains available in the session console."
        } else {
            notice = nil
        }
    }
}

public enum CalibrationVerification: Equatable {
    case loaded, notLoaded, unavailable
}

public enum CommandResults {
    public static func validateOutput(_ url: URL) throws {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard properties.isRegularFile == true, (properties.fileSize ?? 0) > 0 else {
            throw ArgumentError.invalid("The command produced an empty or invalid " + url.lastPathComponent)
        }
        switch url.pathExtension.lowercased() {
        case "icc", "icm":
            try NativeMonitorProfile.verify(Data(contentsOf: url))
        case "cal":
            let text = try String(contentsOf: url, encoding: .utf8)
            // dispcal can append a second CGATS table with characterization data.
            guard let end = text.range(of: #"(?m)^[ \t]*END_DATA[ \t]*(?:#[^\r\n]*)?(?=\r?$)"#, options: .regularExpression) else {
                throw ArgumentError.invalid("The calibration curve table is incomplete.")
            }
            let table = try CGATSTable(text: String(text[..<end.upperBound]), signatures: ["CAL"], context: "Calibration curves")
            try validateCalibration(table)
        default: break
        }
    }

    static func validateCalibration(_ table: CGATSTable) throws {
        guard table.metadata["DEVICE_CLASS"] == "DISPLAY", table.metadata["COLOR_REP"] == "RGB" else {
            throw ArgumentError.invalid("Expected a DISPLAY calibration with RGB device values.")
        }
        let required = ["RGB_I", "RGB_R", "RGB_G", "RGB_B"]
        let columns = required.compactMap { table.fields.firstIndex(of: $0) }
        guard Set(table.fields).count == table.fields.count, columns.count == required.count,
              table.metadata["NUMBER_OF_FIELDS"].flatMap(Int.init) == table.fields.count,
              let rows = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), rows >= 2,
              rows == table.samples.count / table.fields.count, table.samples.count % table.fields.count == 0 else {
            throw ArgumentError.invalid("The calibration file has incomplete RGB curves.")
        }
        var previousInput = -1.0
        for row in 0..<rows {
            guard let input = Double(table.samples[row * table.fields.count + columns[0]]),
                  input > previousInput, row != 0 || input == 0, row != rows - 1 || input == 1 else {
                throw ArgumentError.invalid("The RGB curve inputs must increase strictly from 0 to 1.")
            }
            previousInput = input
            for column in columns.dropFirst() {
                guard let value = Double(table.samples[row * table.fields.count + column]), (0...1).contains(value) else {
                    throw ArgumentError.invalid("The calibration file has invalid RGB curve values.")
                }
            }
        }
    }

    public static func calibrationVerification(in output: String) -> CalibrationVerification {
        // A mismatch is printed with exit status 0 by dispwin 3.5.0.
        let lines = output.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("Verify:") && $0.contains(" is NOT loaded (discrepancy ") }) { return .notLoaded }
        if lines.contains(where: { $0.hasPrefix("Verify:") && $0.contains(" IS loaded (discrepancy ") }) { return .loaded }
        return .unavailable
    }

    public static func failure(for command: Command, output: String) -> String? {
        guard command.tool == .dispwin else { return nil }
        if output.contains("Calibration not loaded because there is no access to the VideoLUT")
            || output.contains("Unable to access VideoLUT so can't install calibration") {
            return "Argyll could not load or install the calibration because this display's video LUT is unavailable. See the session log for details."
        }
        if command.arguments.contains("-V") {
            switch calibrationVerification(in: output) {
            case .loaded: return nil
            case .notLoaded: return "Verification failed: the selected profile's calibration curves are not loaded on this display. See the session log for the measured discrepancy."
            case .unavailable: return "Verification could not be confirmed: Argyll did not report a calibration match. See the session log for details."
            }
        }
        return nil
    }
}
