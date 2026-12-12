import Foundation
import simd

public struct MonitorPatchReading: Codable, Sendable {
    public let rgb: SIMD3<Double>
    public let xyz: SIMD3<Double>
    public let standardXYZ: SIMD3<Double>?
    public let measuredPhotometricY: Double?
    public let acquisition: DisplayAcquisition?
    public var photometricY: Double { measuredPhotometricY ?? xyz.y }

    public init(rgb: SIMD3<Double>, xyz: SIMD3<Double>, standardXYZ: SIMD3<Double>? = nil,
                photometricY: Double? = nil, acquisition: DisplayAcquisition? = nil) {
        self.rgb = rgb
        self.xyz = xyz
        self.standardXYZ = standardXYZ
        self.measuredPhotometricY = photometricY
        self.acquisition = acquisition
    }
}

// A small mean error can hide large opposing errors in the same set of whites.
// Compare individual readings to their group centre in the same observer.
func repeatableWhite(_ samples: [SIMD3<Double>], luminance: [Double]? = nil,
                     maxUV: Double = 0.0008, maxY: Double = 0.03) -> Bool {
    let ys = luminance ?? samples.map(\.y)
    guard !samples.isEmpty, ys.count == samples.count else { return false }
    let mean = samples.reduce(.zero, +) / Double(samples.count)
    let meanY = ys.reduce(0, +) / Double(ys.count)
    guard meanY.isFinite, meanY > 0 else { return false }
    return zip(samples, ys).allSatisfy { xyz, y in
        Chromaticity.xy(xyz) != nil && abs(y - meanY) <= maxY * meanY &&
            (monitorChromaticityError(xyz, mean) ?? .infinity) <= maxUV
    }
}

public enum MonitorToneCurve: String, CaseIterable, Identifiable, Codable, Sendable {
    case gamma22 = "Gamma 2.2"
    case gamma24 = "Gamma 2.4"
    case sRGB = "sRGB"
    case bt1886 = "BT.1886"

    public var id: String { rawValue }

    public func fraction(_ signal: Double, black: Double, white: Double) -> Double {
        switch self {
        case .gamma22: return pow(signal, 2.2)
        case .gamma24: return pow(signal, 2.4)
        case .sRGB: return signal <= 0.04045 ? signal / 12.92 : pow((signal + 0.055) / 1.055, 2.4)
        case .bt1886:
            let b = pow(max(0, black), 1 / 2.4)
            let w = pow(white, 1 / 2.4)
            return (pow(b + (w - b) * signal, 2.4) - max(0, black)) / (white - max(0, black))
        }
    }
}

public enum MonitorWhitePoint: String, CaseIterable, Identifiable, Codable, Sendable {
    case d65 = "D65"
    case d50 = "D50"
    case d55 = "D55"
    case native = "Display white"

    public var id: String { rawValue }

    func unitXYZ(measured: SIMD3<Double>) -> SIMD3<Double> {
        let xy: SIMD2<Double>
        switch self {
        case .native: return measured / measured.y
        case .d65: xy = SIMD2(0.3127, 0.3290)
        case .d50: xy = SIMD2(0.34567, 0.35850)
        case .d55: xy = SIMD2(0.33242, 0.34743)
        }
        return SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y)
    }
}

public struct MonitorCalibrationTarget: Codable, Sendable {
    public var luminance: Double?
    public var whitePoint: MonitorWhitePoint
    public var tone: MonitorToneCurve
    public var whiteChromaticity: SIMD2<Double>?
    public private(set) var i1ProfilerWhitePoint: I1ProfilerWhitePoint?

    public init(luminance: Double?, whitePoint: MonitorWhitePoint, tone: MonitorToneCurve, whiteChromaticity: SIMD2<Double>? = nil) {
        self.luminance = luminance
        self.whitePoint = whitePoint
        self.tone = tone
        self.whiteChromaticity = whiteChromaticity
    }

    public init(luminance: Double?, i1ProfilerWhitePoint: I1ProfilerWhitePoint, tone: MonitorToneCurve) {
        let whitePoint = MonitorWhitePoint(rawValue: i1ProfilerWhitePoint.rawValue.uppercased()) ?? .native
        self.init(luminance: luminance, whitePoint: whitePoint, tone: tone,
                  whiteChromaticity: i1ProfilerWhitePoint.calibrationChromaticity)
        self.i1ProfilerWhitePoint = i1ProfilerWhitePoint
    }

    public func unitWhiteXYZ(measured: SIMD3<Double>) -> SIMD3<Double> {
        if let xy = whiteChromaticity {
            return SIMD3(xy.x / xy.y, 1, (1 - xy.x - xy.y) / xy.y)
        }
        return whitePoint.unitXYZ(measured: measured)
    }
}

public struct MonitorGammaTable: Codable, Sendable {
    public let channels: [[Float]]
    public var count: Int { channels[0].count }

    public init(channels: [[Float]]) throws {
        guard channels.count == 3, let count = channels.first?.count, (2...65_535).contains(count),
              channels.allSatisfy({ $0.count == count && $0.allSatisfy({ $0.isFinite && (0...1).contains($0) }) }) else {
            throw ArgumentError.invalid("The RGB gamma table is invalid.")
        }
        self.channels = channels
    }

    private enum CodingKeys: String, CodingKey { case channels }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(channels: container.decode([[Float]].self, forKey: .channels))
    }

    public static func identity(count: Int) throws -> MonitorGammaTable {
        guard (2...65_535).contains(count) else { throw ArgumentError.invalid("The display’s gamma table size is unsupported.") }
        let linear = (0..<count).map { Float($0) / Float(count - 1) }
        return try MonitorGammaTable(channels: [linear, linear, linear])
    }

    public func scaled(by factor: Float) throws -> MonitorGammaTable {
        try MonitorGammaTable(channels: channels.map { $0.map { $0 * factor } })
    }

    public func matches(_ other: MonitorGammaTable, tolerance: Float = 0.002) -> Bool {
        // Drivers can resample a table. The difference between the linear curves
        // reaches its maximum at a sample position from either table.
        func matchesSamples(_ samples: [Float], interpolating curve: [Float]) -> Bool {
            samples.enumerated().allSatisfy { index, value in
                let position = Double(index) * Double(curve.count - 1) / Double(samples.count - 1)
                let lower = min(curve.count - 2, Int(position))
                let fraction = Float(position - Double(lower))
                let interpolated = curve[lower] + (curve[lower + 1] - curve[lower]) * fraction
                return abs(value - interpolated) <= tolerance
            }
        }
        return zip(channels, other.channels).allSatisfy { ours, theirs in
            matchesSamples(ours, interpolating: theirs) && matchesSamples(theirs, interpolating: ours)
        }
    }
}

public struct MonitorCharacterization {
    public let black: SIMD3<Double>
    public let white: SIMD3<Double>
    let fittedBasis: simd_double3x3
    let ramps: [MonitorRamp]

    public static let rampLevels = [0.08, 0.16, 0.25, 0.40, 0.58, 0.76, 0.90, 1.0]

    public static var chart: [SIMD3<Double>] {
        // Round-robin channels to distribute display and meter drift across the ramps.
        [.zero, .zero, SIMD3(repeating: 1)] + rampLevels.flatMap { level in
            (0..<3).map { channel in
                var drive = SIMD3<Double>.zero
                drive[channel] = level
                return drive
            }
        } + [SIMD3(repeating: 1), .zero]
    }

    public static let holdout: [SIMD3<Double>] = [
        SIMD3(repeating: 0.06), SIMD3(repeating: 0.12), SIMD3(repeating: 0.32),
        SIMD3(repeating: 0.52), SIMD3(repeating: 0.72), SIMD3(repeating: 0.93),
        SIMD3(0.7, 0.4, 0.2), SIMD3(0.16, 0.62, 0.4), SIMD3(0.22, 0.37, 0.81)
    ]

    public init(readings: [MonitorPatchReading], minimumBlackLuminance: Double = 0) throws {
        guard readings.allSatisfy({ sample in
            (0..<3).allSatisfy { (0...1).contains(sample.rgb[$0]) && sample.xyz[$0].isFinite }
        }) else { throw ArgumentError.invalid("The monitor chart contains invalid RGB or XYZ.") }
        func average(_ drive: SIMD3<Double>) throws -> SIMD3<Double> {
            let values = readings.filter { $0.rgb == drive }.map(\.xyz)
            guard !values.isEmpty else { throw ArgumentError.invalid("A required monitor patch is missing.") }
            return values.reduce(.zero, +) / Double(values.count)
        }
        let dark = readings.filter { $0.rgb == .zero }
        guard !dark.isEmpty else { throw ArgumentError.invalid("A required monitor patch is missing.") }
        let whites = readings.filter { $0.rgb == SIMD3(repeating: 1) }
        guard repeatableWhite(whites.map(\.xyz), luminance: whites.map(\.photometricY)) else {
            throw ArgumentError.invalid("The chart whites are missing or inconsistent. Repeat the chart with the same setup.")
        }
        let white = try average(SIMD3(repeating: 1))
        // The original signed measurements are kept in the chart. Only use a
        // nonnegative black point when the repeated measurements are in range.
        let black = dark.allSatisfy { $0.photometricY >= minimumBlackLuminance && $0.xyz.min() >= 0 }
            ? dark.map(\.xyz).reduce(.zero, +) / Double(dark.count) : .zero
        let span = white - black
        guard span.y > 1, white.x > 0, white.z > 0 else {
            throw ArgumentError.invalid("The chart has no usable measured white. Check the meter’s position.")
        }
        let endpoints = try (0..<3).map { channel -> SIMD3<Double> in
            var drive = SIMD3<Double>.zero
            drive[channel] = 1
            return try average(drive) - black
        }
        let basis = simd_double3x3(columns: (endpoints[0], endpoints[1], endpoints[2]))
        let volume = endpoints.reduce(1.0) { $0 * length($1) }
        guard volume > 0, abs(basis.determinant) / volume > 0.01,
              endpoints.allSatisfy({ $0.y > 0 }) else {
            throw ArgumentError.invalid("The measured primaries are too weak or too similar for a display profile.")
        }
        let whiteScales = basis.inverse * span
        guard (0..<3).allSatisfy({ (0.50...1.50).contains(whiteScales[$0]) }) else {
            throw ArgumentError.invalid("The white and primary measurements disagree. Check screen position and display settings.")
        }
        let ramps = try (0..<3).map { channel in
            let endpoint = endpoints[channel]
            let measured = try Self.rampLevels.map { level -> Double in
                var drive = SIMD3<Double>.zero
                drive[channel] = level
                return dot(try average(drive) - black, endpoint) / dot(endpoint, endpoint)
            }
            return MonitorRamp(levels: [0] + Self.rampLevels, responses: [0] + measured)
        }
        self.white = white
        self.black = black
        self.fittedBasis = simd_double3x3(columns: (endpoints[0] * whiteScales.x, endpoints[1] * whiteScales.y, endpoints[2] * whiteScales.z))
        self.ramps = ramps
    }

    public func predict(rgb: SIMD3<Double>) -> SIMD3<Double> {
        let levels = SIMD3(ramps[0].response(at: rgb.x), ramps[1].response(at: rgb.y), ramps[2].response(at: rgb.z))
        return black + fittedBasis * levels
    }

    public func calibration(to target: MonitorCalibrationTarget, count: Int) throws -> MonitorCalibrationPlan {
        guard (2...65_535).contains(count),
              target.luminance.map({ $0 > 1 && $0 <= 10_000 }) ?? true else {
            throw ArgumentError.invalid("Set a valid target luminance for the calibration.")
        }
        let direction = target.unitWhiteXYZ(measured: white)
        let blackDrive = fittedBasis.inverse * black
        let unitDrive = fittedBasis.inverse * direction
        guard unitDrive.min() > 0 else { throw ArgumentError.invalid("The requested white point is outside this display’s measured gamut.") }
        let ceiling = (0..<3).map { (1 + blackDrive[$0]) / unitDrive[$0] }.min() ?? 0
        let goal = min(ceiling, target.luminance ?? ceiling)
        let maximumDrive = unitDrive * goal - blackDrive
        guard goal > black.y + 1, maximumDrive.min() >= 0, maximumDrive.max() <= 1.000001 else {
            throw ArgumentError.invalid("This display cannot reach the requested white and luminance combination.")
        }
        let values = ramps.enumerated().map { channel, ramp in
            (0..<count).map { index in
                let input = Double(index) / Double(count - 1)
                let relative = target.tone.fraction(input, black: black.y, white: goal)
                return Float(ramp.input(for: relative * maximumDrive[channel]))
            }
        }
        return MonitorCalibrationPlan(table: try MonitorGammaTable(channels: values), white: direction * goal,
                                      desiredLuminance: target.luminance,
                                      tone: target.tone)
    }
}

public struct MonitorCalibrationPlan {
    public let table: MonitorGammaTable
    public let white: SIMD3<Double>
    public let desiredLuminance: Double?
    public let tone: MonitorToneCurve
    public var limitedByWhiteHeadroom: Bool { desiredLuminance.map { white.y < $0 - 0.05 } ?? false }

    public func targetY(at signal: Double, black: Double) -> Double {
        black + (white.y - black) * tone.fraction(signal, black: black, white: white.y)
    }
}

struct MonitorRamp {
    let levels: [Double]
    let response: [Double]
    private let derivatives: [Double]

    init(levels: [Double], responses: [Double]) {
        self.levels = levels
        // Pool adjacent decreases instead of letting noisy dark readings invert the LUT.
        var blocks: [(sum: Double, size: Int)] = []
        for value in responses {
            blocks.append((min(1, max(0, value)), 1))
            while blocks.count >= 2 {
                let right = blocks[blocks.count - 1], left = blocks[blocks.count - 2]
                guard left.sum / Double(left.size) > right.sum / Double(right.size) else { break }
                blocks.removeLast(2)
                blocks.append((left.sum + right.sum, left.size + right.size))
            }
        }
        let fitted = blocks.flatMap { Array(repeating: $0.sum / Double($0.size), count: $0.size) }
        response = fitted
        let widths = zip(levels.dropFirst(), levels).map(-)
        let secants = zip(zip(fitted.dropFirst(), fitted).map(-), widths).map(/)
        var slopes = Array(repeating: 0.0, count: fitted.count)
        slopes[0] = Self.endSlope(secants[0], secants[1], widths[0], widths[1])
        let last = secants.count - 1
        slopes[slopes.count - 1] = Self.endSlope(secants[last], secants[last - 1], widths[last], widths[last - 1])
        for index in 1..<(last + 1) where secants[index - 1] > 0 && secants[index] > 0 {
            let left = widths[index - 1]
            let right = widths[index]
            let first = 2 * right + left
            let second = right + 2 * left
            slopes[index] = (first + second) / (first / secants[index - 1] + second / secants[index])
        }
        derivatives = slopes
    }

    private static func endSlope(_ first: Double, _ second: Double, _ width: Double, _ next: Double) -> Double {
        let proposed = ((2 * width + next) * first - width * second) / (width + next)
        return min(3 * first, max(0, proposed))
    }

    func response(at input: Double) -> Double {
        if input <= levels[0] { return response[0] }
        guard let upper = levels.firstIndex(where: { $0 >= input }) else { return response.last! }
        let lower = upper - 1
        let width = levels[upper] - levels[lower]
        let t = (input - levels[lower]) / width
        let t2 = t * t, t3 = t2 * t
        let blend = 3 * t2 - 2 * t3
        return (1 - blend) * response[lower] + blend * response[upper]
            + width * ((t3 - 2 * t2 + t) * derivatives[lower] + (t3 - t2) * derivatives[upper])
    }

    func input(for light: Double) -> Double {
        if light <= 0 { return 0 }
        if light >= 1 { return 1 }
        var lower = 0.0, upper = 1.0
        for _ in 0..<22 {
            let middle = (lower + upper) / 2
            if response(at: middle) < light { lower = middle }
            else { upper = middle }
        }
        return (lower + upper) / 2
    }
}

public func monitorChromaticityError(_ measured: SIMD3<Double>, _ reference: SIMD3<Double>) -> Double? {
    guard let first = Chromaticity.uvPrime(measured), let second = Chromaticity.uvPrime(reference) else { return nil }
    return distance(first, second)
}
