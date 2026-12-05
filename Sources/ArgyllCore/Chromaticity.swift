import simd

public enum Chromaticity {
    public static func xy(_ xyz: SIMD3<Double>) -> SIMD2<Double>? {
        let sum = xyz.x + xyz.y + xyz.z
        guard xyz.allFinite, xyz.min() >= 0, xyz.y > 0, sum.isFinite else { return nil }
        return SIMD2(xyz.x, xyz.y) / sum
    }

    public static func uvPrime(x: Double, y: Double) -> SIMD2<Double>? {
        let denominator = -2 * x + 12 * y + 3
        guard x.isFinite, y.isFinite, y > 0, denominator > 0, denominator.isFinite else { return nil }
        return SIMD2(4 * x, 9 * y) / denominator
    }

    public static func uv1960(x: Double, y: Double) -> SIMD2<Double>? {
        uvPrime(x: x, y: y).map { SIMD2($0.x, $0.y * 2 / 3) }
    }

    static func uvPrime(_ xyz: SIMD3<Double>) -> SIMD2<Double>? {
        let denominator = xyz.x + 15 * xyz.y + 3 * xyz.z
        guard xyz.allFinite, xyz.y > 0, denominator > 0, denominator.isFinite else { return nil }
        return SIMD2(4 * xyz.x, 9 * xyz.y) / denominator
    }

    public static func deltaUVPrime(_ first: SIMD2<Double>, _ second: SIMD2<Double>) -> Double? {
        guard let a = uvPrime(x: first.x, y: first.y), let b = uvPrime(x: second.x, y: second.y) else { return nil }
        return distance(a, b)
    }

    public static func mcCamyCCT(x: Double, y: Double) -> Double? {
        guard x.isFinite, y.isFinite, abs(0.1858 - y) > 1e-12 else { return nil }
        let n = (x - 0.3320) / (0.1858 - y)
        let temperature = ((449 * n + 3525) * n + 6823.3) * n + 5520.33
        return temperature.isFinite && temperature > 0 ? temperature : nil
    }
}
