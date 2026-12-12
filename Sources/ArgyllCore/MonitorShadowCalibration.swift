import simd

/// Refines the 6% neutral patch using the response measured under the base calibration.
public enum MonitorShadowCalibration {
    public enum Phase {
        case calibration, installedD65

        fileprivate var baselineReads: Int { self == .installedD65 ? 6 : 3 }
        fileprivate var responseRepeats: Int { self == .installedD65 ? 2 : 1 }
        fileprivate var attempts: Int { self == .installedD65 ? 4 : 2 }
        fileprivate var trialReads: Int { self == .installedD65 ? 5 : 4 }
    }

    public enum Outcome: String, Codable, Sendable {
        case applied
        case alreadyNeutral
        case belowMeterRange
        case unreliableResponse
        case shadowCheckFailed
        case neighborCheckFailed
        case whiteCheckFailed
    }

    public struct Report: Codable, Sendable {
        public let outcome: Outcome
        public let baseline: [MonitorPatchReading]
        /// The last candidate's measurements, even when that candidate was rejected.
        public let candidate: [MonitorPatchReading]
        public let baselineError: Double?
        public let candidateError: Double?
        public let whiteShift: Double?
        public let failedNeighbor: Double?
    }

    public struct Result {
        /// Nil means the base table is still in use.
        public let table: MonitorGammaTable?
        public let report: Report
    }

    public struct InstalledCheck: Codable, Sendable {
        public let readings: [MonitorPatchReading]
        public let white: SIMD3<Double>
        public let shadowError: Double?
        public let whiteShift: Double?
        public let d65Error: Double?
        public let luminanceAllowance: Double?
        public let passed: Bool
    }

    private static let shadow = 0.06
    private static let lower = 0.04
    private static let upper = 0.078
    private static let neighbors = [lower, 0.08, 0.12, 0.18]
    private static let whiteReads = 3
    private static let neighborReads = 2
    private static let finalShadowReads = 7

    // Budget for all correction attempts, the surrounding gray checks and the final ICC check.
    package static var maximumInstalledReadings: Int {
        let phase = Phase.installedD65
        let surrounding = whiteReads + neighbors.count * neighborReads
        let response = 3 * 2 * phase.responseRepeats
        return surrounding + phase.baselineReads + response + phase.attempts * phase.trialReads
            + surrounding + finalShadowReads + whiteReads
    }

    private static let responseStep = 0.012
    private static let maximumShift = 0.011
    private static let neutralTolerance = 0.003

    /// Leaves a verified table applied. Restores the base table if a trial is rejected or throws.
    @MainActor
    public static func refine(
        base: MonitorGammaTable, targetY: Double, minimumY: Double, phase: Phase = .calibration,
        d65White: SIMD3<Double>? = nil,
        read: (SIMD3<Double>) async throws -> SIMD3<Double>,
        apply: (MonitorGammaTable) async throws -> Void,
        progress: (String) -> Void
    ) async throws -> Result {
        let gray: (Double) -> SIMD3<Double> = { SIMD3(repeating: $0) }
        func capture(_ level: Double, count: Int) async throws -> [MonitorPatchReading] {
            try await collect(rgb: gray(level), count: count, read: read)
        }

        progress("Measure white and nearby grays before shadow correction")
        let white = try await capture(1, count: whiteReads)
        let before = try await capture(shadow, count: phase.baselineReads)
        var nearby: [[MonitorPatchReading]] = []
        for level in neighbors {
            nearby.append(try await capture(level, count: neighborReads))
        }
        let baseline = white + before + nearby.flatMap { $0 }
        let reference = mean(white)
        let initial = mean(before)
        let baselineError = before.allSatisfy { usable($0.xyz, minimumY: minimumY) }
            ? monitorChromaticityError(initial, reference) : nil
        var candidate: [MonitorPatchReading] = []
        var candidateError: Double?
        var whiteShift: Double?
        var failedNeighbor: Double?

        func result(_ outcome: Outcome, table: MonitorGammaTable? = nil) -> Result {
            Result(table: table, report: Report(outcome: outcome, baseline: baseline, candidate: candidate,
                                              baselineError: baselineError, candidateError: candidateError,
                                              whiteShift: whiteShift, failedNeighbor: failedNeighbor))
        }

        guard repeatableWhite(white.map(\.xyz), maxUV: 0.00075, maxY: 0.005),
              white.allSatisfy({ usable($0.xyz, minimumY: minimumY) }),
              phase != .installedD65 || closeToD65(reference, target: d65White) else { return result(.whiteCheckFailed) }
        guard let baselineError, targetY >= minimumY, targetY > 0 else { return result(.belowMeterRange) }
        guard baselineError > neutralTolerance else {
            return result(abs(initial.y - targetY) <= toneTolerance(at: targetY) ? .alreadyNeutral : .shadowCheckFailed)
        }

        progress("Measure individual channel response around 6% gray")
        var columns: [SIMD3<Double>] = []
        for channel in 0..<3 {
            var plus = gray(shadow)
            var minus = plus
            plus[channel] += responseStep
            minus[channel] -= responseStep
            let repeats = phase.responseRepeats
            let high = try await mean(collect(rgb: plus, count: repeats, read: read))
            let low = try await mean(collect(rgb: minus, count: repeats, read: read))
            let highUsable = usable(high, minimumY: minimumY)
            let lowUsable = usable(low, minimumY: minimumY)
            switch (highUsable, lowUsable) {
            case (true, true): columns.append((high - low) / (2 * responseStep))
            case (true, false): columns.append((high - initial) / responseStep)
            case (false, true): columns.append((initial - low) / responseStep)
            case (false, false): return result(.unreliableResponse)
            }
        }
        let response = simd_double3x3(columns: (columns[0], columns[1], columns[2]))
        let volume = columns.map { length($0) }.reduce(1, *)
        guard volume > 0, abs(response.determinant) / volume >= 0.015,
              columns[0].x > 0, columns[1].y > 0, columns[2].z > 0 else { return result(.unreliableResponse) }

        let goal = reference * (targetY / reference.y)
        var shift = bounded(response.inverse * (goal - initial))
        var tableTouched = false
        var outcome = Outcome.unreliableResponse
        do {
            var best: (table: MonitorGammaTable, readings: [MonitorPatchReading], error: Double)?
            var lastTrial: MonitorGammaTable?
            let attempts = phase.attempts
            for attempt in 1...attempts {
                guard let trial = try correctedTable(base, shift: shift) else { break }
                try Task.checkCancellation()
                tableTouched = true
                try await apply(trial)
                lastTrial = trial
                progress("Verify 6% gray correction · attempt \(attempt) of \(attempts)")
                let after = try await capture(shadow, count: phase.trialReads)
                candidate = after
                let measured = mean(after)
                let withinRange = after.allSatisfy { usable($0.xyz, minimumY: minimumY) }
                let delta = withinRange ? monitorChromaticityError(measured, reference) : nil
                candidateError = delta
                let toneAllowance = max(0.02, 0.05 * targetY)
                if let delta, improves(delta, from: baselineError, factor: 0.75),
                   abs(measured.y - targetY) <= abs(initial.y - targetY) + toneAllowance,
                   delta < (best?.error ?? .infinity) {
                    best = (trial, after, delta)
                    if phase == .calibration || delta <= 0.0035 { break }
                }
                outcome = .shadowCheckFailed
                // An out-of-range trial cannot supply a reliable chromaticity residual.
                shift = withinRange ? bounded(shift + 0.65 * (response.inverse * (goal - measured))) : 0.5 * shift
            }

            if let best {
                if lastTrial?.channels != best.table.channels { try await apply(best.table) }
                candidate = best.readings
                candidateError = best.error
                progress("Check nearby grays and confirm the white point")
                var verifiedNeighbors: [[MonitorPatchReading]] = []
                for level in neighbors {
                    verifiedNeighbors.append(try await capture(level, count: neighborReads))
                }
                let newWhite = try await capture(1, count: whiteReads)
                candidate += verifiedNeighbors.flatMap { $0 } + newWhite
                let verifiedWhite = mean(newWhite)
                whiteShift = monitorChromaticityError(verifiedWhite, reference)
                if repeatableWhite(newWhite.map(\.xyz), maxUV: 0.00075, maxY: 0.005),
                   newWhite.allSatisfy({ usable($0.xyz, minimumY: minimumY) }),
                   stableWhite(verifiedWhite, from: reference),
                   phase != .installedD65 || closeToD65(verifiedWhite, target: d65White) {
                    for (index, pair) in zip(nearby, verifiedNeighbors).enumerated() {
                        if !checksNeighbor(before: pair.0, after: pair.1, white: reference, minimumY: minimumY) {
                            failedNeighbor = neighbors[index]
                            break
                        }
                    }
                    if failedNeighbor == nil {
                        try Task.checkCancellation()
                        return result(.applied, table: best.table)
                    }
                    outcome = .neighborCheckFailed
                } else {
                    outcome = .whiteCheckFailed
                }
            }
        } catch {
            if tableTouched { try await apply(base) }
            throw error
        }
        if tableTouched { try await apply(base) }
        return result(outcome)
    }

    /// Remeasures the production ICC after the shadow table has been assigned in its durable location.
    @MainActor
    public static func verifyInstalledD65(
        _ trial: Report, targetY: Double, minimumY: Double, expectedWhiteY: Double? = nil, d65White: SIMD3<Double>? = nil,
        read: (SIMD3<Double>) async throws -> SIMD3<Double>
    ) async throws -> InstalledCheck {
        let whiteDrive = SIMD3<Double>(repeating: 1)
        let baselineWhite = trial.baseline.filter { $0.rgb == whiteDrive }
        let shadowReadings = try await collect(rgb: SIMD3(repeating: shadow), count: finalShadowReads, read: read)
        let whiteReadings = try await collect(rgb: whiteDrive, count: whiteReads, read: read)
        let shadowXYZ = mean(shadowReadings)
        let white = mean(whiteReadings)
        let oldWhite = baselineWhite.isEmpty ? nil : mean(baselineWhite)
        let reliableShadow = shadowReadings.allSatisfy { usable($0.xyz, minimumY: minimumY) }
        let shadowError = reliableShadow ? monitorChromaticityError(shadowXYZ, white) : nil
        let whiteShift = oldWhite.flatMap { monitorChromaticityError(white, $0) }
        let d65Error = monitorChromaticityError(white, d65White ?? MonitorWhitePoint.d65.unitXYZ(measured: white))
        let toneTolerance = toneTolerance(at: targetY)
        let repeatCount = Double(shadowReadings.count)
        let squaredDeviations = shadowReadings.reduce(0.0) { sum, reading in
            let deviation = reading.xyz.y - shadowXYZ.y
            return sum + deviation * deviation
        }
        // Two estimated standard errors cover borderline readings. Cap the added margin
        // so an inconsistent series cannot excuse a substantial tone error.
        let standardError = sqrt(squaredDeviations / (repeatCount * (repeatCount - 1)))
        let luminanceAllowance = min(0.25 * toneTolerance, 2 * standardError)
        let acceptableGray = shadowError.map { error in
            if trial.outcome == .alreadyNeutral { return error <= neutralTolerance }
            return trial.baselineError.map { improves(error, from: $0, factor: 0.85) } ?? false
        } ?? false
        let passed = repeatableWhite(baselineWhite.map(\.xyz), maxUV: 0.00075, maxY: 0.005)
            && repeatableWhite(whiteReadings.map(\.xyz), maxUV: 0.00075, maxY: 0.005)
            && whiteReadings.allSatisfy { usable($0.xyz, minimumY: minimumY) }
            && closeToD65(white, target: d65White) && (oldWhite.map { stableWhite(white, from: $0) } ?? false)
            && (expectedWhiteY.map { abs(white.y - $0) <= 0.03 * $0 } ?? true)
            && abs(shadowXYZ.y - targetY) <= toneTolerance + luminanceAllowance
            && acceptableGray
        return InstalledCheck(readings: shadowReadings + whiteReadings, white: white, shadowError: shadowError,
                              whiteShift: whiteShift, d65Error: d65Error, luminanceAllowance: luminanceAllowance, passed: passed)
    }

    private static func toneTolerance(at luminance: Double) -> Double {
        max(0.04, 0.05 * luminance)
    }

    private static func improves(_ error: Double, from baseline: Double, factor: Double) -> Bool {
        error <= factor * baseline && baseline - error >= 0.001
    }

    private static func closeToD65(_ white: SIMD3<Double>, target: SIMD3<Double>?) -> Bool {
        (monitorChromaticityError(white, target ?? MonitorWhitePoint.d65.unitXYZ(measured: white)) ?? .infinity) <= 0.00075
    }

    private static func stableWhite(_ white: SIMD3<Double>, from reference: SIMD3<Double>) -> Bool {
        (monitorChromaticityError(white, reference) ?? .infinity) <= 0.00075 && abs(white.y - reference.y) <= 0.005 * reference.y
    }

    private static func collect(rgb: SIMD3<Double>, count: Int,
                                read: (SIMD3<Double>) async throws -> SIMD3<Double>) async throws -> [MonitorPatchReading] {
        var readings: [MonitorPatchReading] = []
        for _ in 0..<count {
            try Task.checkCancellation()
            readings.append(MonitorPatchReading(rgb: rgb, xyz: try await read(rgb)))
        }
        return readings
    }

    private static func mean(_ readings: [MonitorPatchReading]) -> SIMD3<Double> {
        readings.reduce(.zero) { $0 + $1.xyz } / Double(readings.count)
    }

    private static func usable(_ xyz: SIMD3<Double>, minimumY: Double) -> Bool {
        xyz.x.isFinite && xyz.y.isFinite && xyz.z.isFinite && xyz.min() > 0 && xyz.y >= minimumY
    }

    private static func checksNeighbor(before: [MonitorPatchReading], after: [MonitorPatchReading],
                                       white: SIMD3<Double>, minimumY: Double) -> Bool {
        let old = mean(before)
        let new = mean(after)
        guard abs(new.y - old.y) <= max(0.04, 0.08 * old.y) else { return false }
        // At the meter floor, compare luminance only unless the baseline was measurably in range.
        guard before.allSatisfy({ usable($0.xyz, minimumY: minimumY) }) else { return true }
        guard after.allSatisfy({ usable($0.xyz, minimumY: minimumY) }),
              let oldError = monitorChromaticityError(old, white),
              let newError = monitorChromaticityError(new, white) else { return false }
        return newError <= oldError + 0.003
    }

    private static func bounded(_ shift: SIMD3<Double>) -> SIMD3<Double> {
        let peak = abs(shift).max()
        return peak > maximumShift ? shift * (maximumShift / peak) : shift
    }

    static func correctedTable(_ table: MonitorGammaTable, shift: SIMD3<Double>) throws -> MonitorGammaTable? {
        guard (0..<3).allSatisfy({ shift[$0].isFinite }) else { return nil }
        let shift = bounded(shift)
        var channels = table.channels
        let last = table.count - 1
        for index in 1..<last {
            let input = Double(index) / Double(last)
            guard input > lower && input < upper else { continue }
            let phase = input <= shadow ? (input - lower) / (shadow - lower) : (upper - input) / (upper - shadow)
            let blend = phase * phase * (3 - 2 * phase)
            // The maximum shift keeps the warped input monotone on both sides of the anchor.
            for channel in 0..<3 {
                let curve = table.channels[channel]
                let position = (input + shift[channel] * blend) * Double(last)
                let left = Int(position)
                let fraction = Float(position - Double(left))
                channels[channel][index] = curve[left] + fraction * (curve[left + 1] - curve[left])
            }
        }
        guard channels != table.channels,
              channels.allSatisfy({ zip($0, $0.dropFirst()).allSatisfy { $0 <= $1 } }) else { return nil }
        return try MonitorGammaTable(channels: channels)
    }
}
