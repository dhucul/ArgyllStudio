/// Compatibility constants for earlier charts and the external dispwin sequence.
public enum NativePatchProtocol {
    public static let identifier = DirectPatchProtocol.legacy.id
    public static let windowAreaFraction = DirectPatchProtocol.legacy.area.fraction
    public static let settlingTime = DirectPatchProtocol.legacy.delay.duration

    static let chartKeyword = "ARGYLLSTUDIO_PATCH_PROTOCOL"
}

/// The illuminated fraction of the display is independent of the RGB drive level.
package struct DirectPatchProtocol: Equatable, Sendable {
    package enum Area: Int, CaseIterable, Sendable {
        case ten = 10, quarter = 25, half = 50, full = 100
        package var fraction: Double { Double(rawValue) / 100 }
        package var label: String { self == .full ? "Full screen" : "\(rawValue)% area" }
    }

    package enum Delay: Int, CaseIterable, Sendable {
        case brief = 300, medium = 2000, long = 5000, extended = 10000, minute = 60000
        package var duration: Duration { .milliseconds(rawValue) }
        package var label: String { self == .brief ? "300 ms" : "\(rawValue / 1000) s" }
    }

    package let area: Area
    package let delay: Delay
    package var id: String { "L\(area.rawValue)_\(area == .full ? "FULL" : "BLACK")_\(delay.rawValue)MS" }
    package var label: String { "\(area.label) · \(delay.label)" }

    package static let legacy = Self(area: .ten, delay: .brief)
    package static func automatic(displayName: String?) -> Self {
        displayName == "Studio Display XDR" ? Self(area: .quarter, delay: .long) : .legacy
    }

    package var installedVerificationWarning: String? {
        let count = MonitorShadowCalibration.maximumInstalledReadings
        guard delay.duration * count >= NativeI1Pro3Plus.calibrationLifetime else { return nil }
        return "At \(delay.label) per patch, optical ICC verification can exceed the i1Pro 3 Plus’s 30-minute tile calibration. Use a shorter delay when creating the profile to allow the full check."
    }

    package func validateSpectrometerChart(minimumReadings: Int) throws {
        // Even with zero integration time a full pass must fit in one tile calibration.
        guard delay.duration * minimumReadings < NativeI1Pro3Plus.calibrationLifetime else {
            throw ArgumentError.invalid("Settling alone would exceed the 30-minute tile calibration. Choose a shorter settling time for this chart.")
        }
    }

    package init(area: Area, delay: Delay) {
        self.area = area
        self.delay = delay
    }

    package init?(id: String) {
        for area in Area.allCases {
            for delay in Delay.allCases {
                let candidate = Self(area: area, delay: delay)
                if candidate.id == id { self = candidate; return }
            }
        }
        return nil
    }
}
