import Foundation

enum CorrelatedColorTemperature {
    private static let temperatureRange = 1_000.0...20_000.0
    private static let step = 100.0
    private static let maximumDistance = 0.05

    private struct IntegrationPoint {
        let exponentFactor: Double
        let weightedXYZ: SIMD3<Double>
    }

    private static let standardCurve = (try? CIE1931.curves.get()).map(integrationPoints)
    private static let locus = standardCurve.map(makeLocus) ?? []

    private static func integrationPoints(_ observer: [[Double]]) -> [IntegrationPoint] {
        // Apply two-point Gaussian quadrature in each interval of the piecewise-linear CMF.
        // Subdivide widely spaced wavelengths so the Planck spectrum is sampled at a consistent resolution.
        let node = 1 / sqrt(3.0)
        let secondRadiationConstant = 1.4388e7 // nm·K
        return zip(observer, observer.dropFirst()).flatMap { a, b in
            let start = SIMD3(a[1], a[2], a[3])
            let slope = (SIMD3(b[1], b[2], b[3]) - start) / (b[0] - a[0])
            let count = Int(ceil((b[0] - a[0]) / 5))
            let width = (b[0] - a[0]) / Double(count)
            return (0..<count).flatMap { part in
                let center = (Double(part) + 0.5) * width
                return [-node, node].map { offset in
                    let position = center + offset * width / 2
                    let wavelength = a[0] + position
                    let weight = pow(560 / wavelength, 5) * width / 2
                    return IntegrationPoint(exponentFactor: secondRadiationConstant / wavelength,
                                            weightedXYZ: weight * (start + position * slope))
                }
            }
        }
    }

    private static func makeLocus(_ observer: [IntegrationPoint]) -> [(kelvin: Double, uv: SIMD2<Double>)] {
        // Include a sample beyond each reporting limit so the fit can straddle it.
        return stride(from: temperatureRange.lowerBound - step, through: temperatureRange.upperBound + step, by: step)
            .map { ($0, planckianUV(kelvin: $0, observer: observer)) }
    }

    // CIE S 017:2020, 17-23-068. Search in (u′, 2v′/3), equivalent to CIE 1960 (u, v).
    static func kelvin(for xy: SIMD2<Double>, observer selected: [[Double]]? = nil) -> Double? {
        let selectedCurve = selected.map(integrationPoints)
        guard let observer = selectedCurve ?? standardCurve else { return nil }
        let locus = selectedCurve.map(makeLocus) ?? Self.locus
        let uv = cie1960UV(SIMD3(xy.x, xy.y, 1 - xy.x - xy.y))
        func squaredDistance(to point: SIMD2<Double>) -> Double {
            let delta = uv - point
            return delta.x * delta.x + delta.y * delta.y
        }
        guard let nearest = locus.indices.min(by: { squaredDistance(to: locus[$0].uv) < squaredDistance(to: locus[$1].uv) }),
              nearest > 0, nearest < locus.count - 1 else { return nil }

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

    private static func planckianUV(kelvin: Double, observer: [IntegrationPoint]) -> SIMD2<Double> {
        let xyz = observer.reduce(SIMD3<Double>.zero) { sum, point in
            sum + point.weightedXYZ / expm1(point.exponentFactor / kelvin)
        }
        return cie1960UV(xyz)
    }

    private static func cie1960UV(_ xyz: SIMD3<Double>) -> SIMD2<Double> {
        let denominator = xyz.x + 15 * xyz.y + 3 * xyz.z
        return SIMD2(4 * xyz.x, 6 * xyz.y) / denominator
    }
}
