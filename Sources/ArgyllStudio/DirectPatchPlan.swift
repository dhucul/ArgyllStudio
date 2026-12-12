import ArgyllCore
import Foundation

/// Snapshot the patch selection before starting an asynchronous meter operation.
enum DirectPatchPlan: Equatable {
    case single(level: Double, colour: SlitComparisonPatch)
    case greyscale

    static let levels = [100, 75, 50, 25, 10, 5, 3, 2, 1, 0]
    static let levelList = levels.map { "\($0)%" }.joined(separator: " → ")

    var label: String {
        switch self {
        case .greyscale: return "Automatic greyscale"
        case .single(let level, let colour):
            let name = colour == .neutral && level == 100 ? "White" : colour.rawValue
            return "\(name) \(String(format: "%.0f", level))%"
        }
    }

    struct Step {
        let percent: Double
        let rgb: SIMD3<Double>
    }

    var steps: [Step] {
        switch self {
        case .single(let level, let colour):
            return [Step(percent: level, rgb: colour.rgb * (level / 100))]
        case .greyscale:
            return Self.levels.map { Step(percent: Double($0), rgb: SIMD3(repeating: Double($0) / 100)) }
        }
    }

    @MainActor
    func run<Sample>(verify: () throws -> Void = {},
                     measure: (Step, Int, Int) async throws -> Sample,
                     accept: (Step, Sample) throws -> Void) async throws {
        let patches = steps
        for (index, step) in patches.enumerated() {
            try Task.checkCancellation()
            try verify()
            let sample = try await measure(step, index + 1, patches.count)
            try Task.checkCancellation()
            try verify()
            try accept(step, sample)
        }
    }
}

/// One snapshot drives both the requested exposure and the saved result labels.
struct DirectPatchSettings: Equatable {
    let plan: DirectPatchPlan
    let bypass: Bool
    let grid: NativeSpectralGrid?
    let exposure: NativeDisplayExposure?

    private var details: [String] {
        var parts: [String] = []
        if let grid { parts.append(grid == .standard ? "10 nm" : "3.33 nm") }
        if let exposure { parts.append(exposure == .standard ? "Standard exposure" : exposure.title) }
        if bypass { parts.append("Curves bypassed") }
        return parts
    }

    var label: String { ([plan.label] + details).joined(separator: " · ") }

    var method: String {
        // GreyscaleReading adds the individual level when it commits each row.
        let patch = plan == .greyscale ? [] : [plan.label]
        return ([DisplayMeasurementMode.direct.rawValue] + patch + details).joined(separator: " · ")
    }
}

struct GreyscaleReading: Identifiable {
    let percent: Int
    let reading: WhiteReading
    var id: UUID { reading.id }

    // Before sequence IDs, a completed run was stored as ten consecutive direct readings.
    // Never attach an incomplete run to the nearest white in history.
    static func restoreHistory(_ history: inout [WhiteReading]) {
        let levels = DirectPatchPlan.levels
        for index in history.indices {
            history[index].restoreDirectMeterRange()
            let white = history[index]
            guard white.greyscaleSequenceID == nil, white.greyscalePercent == 100,
                  history.count - index >= levels.count,
                  let method = captureMethod(white) else { continue }

            let indices = index..<(index + levels.count)
            // An i1Pro3 display run cannot span two tile calibration windows.
            if white.instrumentName == DirectInstrument.spectrometer.rawValue,
               history[indices.upperBound - 1].date.timeIntervalSince(white.date) >= 30 * 60 { continue }
            let matches = zip(indices, levels).allSatisfy { i, level in
                let row = history[i]
                return row.greyscaleSequenceID == nil && row.greyscalePercent == level &&
                    row.instrumentName == white.instrumentName && row.source == white.source &&
                    row.observer == white.observer && row.observerSHA256 == white.observerSHA256 &&
                    row.correctionPath == white.correctionPath && captureMethod(row) == method &&
                    (i == index || row.date >= history[i - 1].date)
            }
            if matches {
                for i in indices { history[i].greyscaleSequenceID = white.id }
            }
        }
    }

    private static func captureMethod(_ row: WhiteReading) -> String? {
        guard let percent = row.greyscalePercent, let method = row.method,
              method.hasPrefix(DisplayMeasurementMode.direct.rawValue) else { return nil }
        let suffix = " · Greyscale \(percent)%"
        guard method.hasSuffix(suffix) else { return nil }
        // Calibration can retain the baseline on the dark end of a corrected run.
        return String(method.dropLast(suffix.count))
            .replacingOccurrences(of: " · Baseline below meter range", with: " · Slit corrected")
    }

    init?(stored: WhiteReading) {
        guard let level = stored.greyscalePercent else { return nil }
        percent = level
        reading = stored
    }

    init(percent: Int, reading: WhiteReading, sequenceID: UUID? = nil) {
        self.percent = percent
        var labelled = reading
        labelled.greyscalePercent = percent
        labelled.greyscaleSequenceID = sequenceID ?? reading.id
        labelled.method = (reading.method ?? "Direct USB") + " · Greyscale \(percent)%"
        self.reading = labelled
    }
}

/// A preset can keep its identity when its assigned ICC changes.
struct DirectDisplaySetup: Equatable {
    let display: String
    let preset: String
    let profileHash: String

    @MainActor static func current(display: UInt32) throws -> Self {
        guard let id = NativeProfileAssignment.identifier(display: display),
              let hash = NativeProfileAssignment.fingerprint(display: display) else {
            throw ArgumentError.invalid("Could not identify the display and its active ICC profile.")
        }
        return Self(display: id, preset: try NativeColorSyncCalibration.presetIdentifier(display: display),
                    profileHash: hash)
    }

    func validate(_ current: Self) throws {
        guard self == current else {
            throw ArgumentError.invalid("The display, preset or ICC profile changed. Restore the original setup and repeat the measurement.")
        }
    }
}

extension SlitFunctionComparison {
    func primaryLabel(forCalibration: Bool) -> String {
        guard forCalibration else { return "Slit baseline" }
        return corrected.slitCorrectionApplied == true ? "Slit corrected" : "Baseline below meter range"
    }

    func primaryReading(forCalibration: Bool) -> NativeMeterReading {
        // The corrected branch retains the baseline below the supported meter range.
        forCalibration ? corrected : baseline
    }
}
