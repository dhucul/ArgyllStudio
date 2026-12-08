import Foundation

public struct ReflectiveDensity: Encodable, Equatable, Sendable {
    public let cyan: Double
    public let magenta: Double
    public let yellow: Double
    public let visual: Double

    /// A 10 nm estimate from ANSI/ISO 5-3:1995 Tables 2 and 5. For paper-relative
    /// density, divide each weighted reflectance by the matching paper channel.
    public init?(swatch: ReflectiveSwatchReading, paper: ReflectiveSwatchReading? = nil) {
        if let paper {
            guard swatch.condition == paper.condition, swatch.slitFunctionID == paper.slitFunctionID else { return nil }
        }
        let sample = Self.responses(swatch.reflectance)
        let white = paper.map { Self.responses($0.reflectance) } ?? SIMD4(repeating: 1)
        guard sample.min() > 0, white.min() > 0 else { return nil }
        let ratios = white / sample
        guard (0..<4).allSatisfy({ ratios[$0].isFinite && ratios[$0] > 0 }) else { return nil }
        cyan = log10(ratios.x)
        magenta = log10(ratios.y)
        yellow = log10(ratios.z)
        visual = log10(ratios.w)
    }

    private static func responses(_ reflectance: [Double]) -> SIMD4<Double> {
        let start = Int(ReflectiveSwatchReading.startNanometers)
        let step = Int(ReflectiveSwatchReading.spacingNanometers)
        let responses = [red, green, blue, luminance].map { $0.weightedMean(reflectance, start: start, step: step) }
        return SIMD4(responses[0], responses[1], responses[2], responses[3])
    }

    private struct Response {
        let firstWavelength: Int
        let weights: [Double]

        init(_ firstWavelength: Int, _ logProducts: [Int]) {
            self.firstWavelength = firstWavelength
            weights = logProducts.map { pow(10, (Double($0) - 5000) / 1000) }
        }

        func weightedMean(_ spectrum: [Double], start: Int, step: Int) -> Double {
            var sum = 0.0
            var totalWeight = 0.0
            for (index, weight) in weights.enumerated() {
                // Extend the nearest measured band to the tails of the published response.
                let band = min(spectrum.count - 1, max(0, (firstWavelength - start) / step + index))
                sum += spectrum[band] * weight
                totalWeight += weight
            }
            return sum / totalWeight
        }
    }

    private static let red = Response(570, [
        1778, 2653, 4477, 5000, 4929, 4740, 4398, 4000, 3699, 3176, 2699, 2477, 2176, 1699, 1000
    ])
    private static let green = Response(480, [
        3000, 3699, 4447, 4833, 4964, 5000, 4944, 4820, 4623, 4342, 3954, 3398, 2845, 1954, 1000
    ])
    private static let blue = Response(350, [
        1000, 1301, 2000, 2477, 3176, 3778, 4230, 4602, 4778, 4914, 4973, 5000, 4987, 4929, 4813, 4602,
        4255, 3699, 2301, 1602
    ])
    private static let luminance = Response(410, [
        1322, 1914, 2447, 2811, 3090, 3346, 3582, 3818, 4041, 4276, 4513, 4702, 4825, 4905, 4957, 4989,
        5000, 4989, 4956, 4902, 4827, 4731, 4593, 4433, 4238, 4013, 3749, 3490, 3188, 2901, 2622, 2334,
        2041, 1732, 1431, 1146
    ])
}
