import Foundation

enum CorrelatedColorTemperature {
    private static let temperatureRange = 1_000.0...20_000.0
    private static let step = 100.0
    private static let maximumDistance = 0.05

    private static let locus: [(kelvin: Double, uv: SIMD2<Double>)] = {
        guard let observer = try? CIE1931.curves.get() else { return [] }
        // Include a sample beyond each reporting limit so the fit can straddle it.
        return stride(from: temperatureRange.lowerBound - step, through: temperatureRange.upperBound + step, by: step)
            .map { ($0, planckianUV(kelvin: $0, observer: observer)) }
    }()

    // CIE S 017:2020, 17-23-068. Search in (u′, 2v′/3), equivalent to CIE 1960 (u, v).
    static func kelvin(for xy: SIMD2<Double>) -> Double? {
        let uv = cie1960UV(SIMD3(xy.x, xy.y, 1 - xy.x - xy.y))
        func squaredDistance(to point: SIMD2<Double>) -> Double {
            let delta = uv - point
            return delta.x * delta.x + delta.y * delta.y
        }
        guard let nearest = locus.indices.min(by: { squaredDistance(to: locus[$0].uv) < squaredDistance(to: locus[$1].uv) }),
              nearest > 0, nearest < locus.count - 1,
              let observer = try? CIE1931.curves.get() else { return nil }

        var lower = locus[nearest - 1].kelvin
        var upper = locus[nearest + 1].kelvin
        while upper - lower > 0.001 {
            let left = lower + (upper - lower) / 3
            let right = upper - (upper - lower) / 3
            if squaredDistance(to: planckianUV(kelvin: left, observer: observer))
                < squaredDistance(to: planckianUV(kelvin: right, observer: observer)) {
                upper = right
            } else {
                lower = left
            }
        }
        let kelvin = (lower + upper) / 2
        guard temperatureRange.contains(kelvin.rounded()),
              squaredDistance(to: planckianUV(kelvin: kelvin, observer: observer)) <= maximumDistance * maximumDistance
        else { return nil }
        return kelvin
    }

    private static func planckianUV(kelvin: Double, observer: [[Double]]) -> SIMD2<Double> {
        // The wavelength-independent scale factor cancels in chromaticity.
        let secondRadiationConstant = 1.4388e7 // nm·K
        var xyz = SIMD3<Double>.zero
        for row in observer {
            let wavelength = row[0]
            let relativeRadiance = pow(560 / wavelength, 5) / expm1(secondRadiationConstant / (wavelength * kelvin))
            xyz += relativeRadiance * SIMD3(row[1], row[2], row[3])
        }
        return cie1960UV(xyz)
    }

    private static func cie1960UV(_ xyz: SIMD3<Double>) -> SIMD2<Double> {
        let denominator = xyz.x + 15 * xyz.y + 3 * xyz.z
        return SIMD2(4 * xyz.x, 6 * xyz.y) / denominator
    }
}
