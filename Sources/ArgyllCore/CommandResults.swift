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
