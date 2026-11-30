import simd

/// Refines the 6% neutral patch using the response measured under the base calibration.
public enum MonitorShadowCalibration {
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

    private static let shadow = 0.06
    private static let lower = 0.04
    private static let upper = 0.078
    private static let neighbors = [lower, 0.08, 0.12, 0.18]
    private static let responseStep = 0.012
    private static let maximumShift = 0.011
    private static let neutralTolerance = 0.003

    /// Leaves a verified table applied. Restores the base table if a trial is rejected or throws.
    @MainActor
    public static func refine(
        base: MonitorGammaTable, targetY: Double, minimumY: Double,
        read: (SIMD3<Double>) async throws -> SIMD3<Double>,
        apply: (MonitorGammaTable) throws -> Void,
        progress: (String) -> Void
    ) async throws -> Result {
        let gray: (Double) -> SIMD3<Double> = { SIMD3(repeating: $0) }
        func capture(_ level: Double, count: Int) async throws -> [MonitorPatchReading] {
            try await collect(rgb: gray(level), count: count, read: read)
        }

        progress("Measure white and nearby grays before shadow correction")
        let white = try await capture(1, count: 3)
        let before = try await capture(shadow, count: 3)
        var nearby: [[MonitorPatchReading]] = []
        for level in neighbors {
            nearby.append(try await capture(level, count: 2))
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

        guard white.allSatisfy({ usable($0.xyz, minimumY: minimumY) }) else { return result(.whiteCheckFailed) }
        guard let baselineError, targetY >= minimumY, targetY > 0 else { return result(.belowMeterRange) }
        guard baselineError > neutralTolerance else { return result(.alreadyNeutral) }

        progress("Measure individual channel response around 6% gray")
        var columns: [SIMD3<Double>] = []
        for channel in 0..<3 {
            var plus = gray(shadow)
            var minus = plus
            plus[channel] += responseStep
            minus[channel] -= responseStep
            let high = try await read(plus)
            let low = try await read(minus)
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
            for attempt in 1...2 {
                guard let trial = try correctedTable(base, shift: shift) else { break }
                try Task.checkCancellation()
                tableTouched = true
                try apply(trial)
                progress("Verify 6% gray correction · attempt \(attempt) of 2")
                let after = try await capture(shadow, count: 4)
                candidate = after
                let measured = mean(after)
                let withinRange = after.allSatisfy { usable($0.xyz, minimumY: minimumY) }
                let delta = withinRange ? monitorChromaticityError(measured, reference) : nil
                candidateError = delta
                let toneAllowance = max(0.02, 0.05 * targetY)
                guard let delta, delta <= 0.75 * baselineError, baselineError - delta >= 0.001,
                      abs(measured.y - targetY) <= abs(initial.y - targetY) + toneAllowance else {
                    outcome = .shadowCheckFailed
                    // An out-of-range trial cannot supply a reliable chromaticity residual.
                    shift = withinRange ? bounded(shift + 0.65 * (response.inverse * (goal - measured))) : 0.5 * shift
                    continue
                }

                progress("Check nearby grays and confirm the white point")
                var verifiedNeighbors: [[MonitorPatchReading]] = []
                for level in neighbors {
                    verifiedNeighbors.append(try await capture(level, count: 2))
                }
                let newWhite = try await capture(1, count: 3)
                candidate += verifiedNeighbors.flatMap { $0 } + newWhite
                let verifiedWhite = mean(newWhite)
                whiteShift = monitorChromaticityError(verifiedWhite, reference)
                guard newWhite.allSatisfy({ usable($0.xyz, minimumY: minimumY) }),
                      (whiteShift ?? .infinity) <= 0.00075,
                      abs(verifiedWhite.y - reference.y) <= 0.005 * reference.y else {
                    outcome = .whiteCheckFailed
                    break
                }

                for (index, pair) in zip(nearby, verifiedNeighbors).enumerated() {
                    if !checksNeighbor(before: pair.0, after: pair.1, white: reference, minimumY: minimumY) {
                        failedNeighbor = neighbors[index]
                        break
                    }
                }
                guard failedNeighbor == nil else {
                    outcome = .neighborCheckFailed
                    break
                }
                try Task.checkCancellation()
                return result(.applied, table: trial)
            }
        } catch {
            if tableTouched { try apply(base) }
            throw error
        }
        if tableTouched { try apply(base) }
        return result(outcome)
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
