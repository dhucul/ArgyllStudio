import Foundation
import simd

public enum I1ProfilerWhitePoint: String, CaseIterable, Identifiable, Codable, Sendable {
    case d50, d55, d65, d75, native
    case daylight5000, daylight5500, daylight6000, daylight6500, daylight7000, daylight7500

    public var id: Self { self }

    public var title: String {
        switch self {
        case .d50: return "D50 · 5003 K"
        case .d55: return "D55 · 5503 K"
        case .d65: return "D65 · 6504 K"
        case .d75: return "D75 · 7504 K"
        case .native: return "Display white"
        case .daylight5000: return "Daylight · 5000 K"
        case .daylight5500: return "Daylight · 5500 K"
        case .daylight6000: return "Daylight · 6000 K"
        case .daylight6500: return "Daylight · 6500 K"
        case .daylight7000: return "Daylight · 7000 K"
        case .daylight7500: return "Daylight · 7500 K"
        }
    }

    /// Named CIE values from Prism profile parameters and sampled numeric daylight targets from i1Profiler 3.8.8.
    public var calibrationChromaticity: SIMD2<Double>? {
        switch self {
        case .d50: return SIMD2(0.345700, 0.358540)
        case .d55: return SIMD2(0.332430, 0.347439)
        case .d65: return SIMD2(0.312711, 0.329008)
        case .d75: return SIMD2(0.299020, 0.314850)
        case .native: return nil
        case .daylight5000: return SIMD2(0.344427461, 0.356502426)
        case .daylight5500: return SIMD2(0.332051331, 0.346481570)
        case .daylight6000: return SIMD2(0.321227084, 0.336977502)
        case .daylight6500: return SIMD2(0.312808052, 0.329129106)
        case .daylight7000: return SIMD2(0.305770195, 0.322249713)
        case .daylight7500: return SIMD2(0.299826221, 0.316206131)
        }
    }

    /// The target readout evaluates the named CIE values at their nominal daylight temperatures.
    public var namedTargetReadout: SIMD2<Double>? {
        switch self {
        case .d50: return SIMD2(0.345669187, 0.358496180)
        case .d55: return SIMD2(0.332424235, 0.347426094)
        case .d65: return SIMD2(0.312726615, 0.329023130)
        case .d75: return SIMD2(0.299020812, 0.314851547)
        default: return nil
        }
    }
}

public struct I1ProfilerWhiteComparison: Codable, Equatable, Sendable {
    public let directXYZ: SIMD3<Double>
    public let modeledXYZ: SIMD3<Double>
    public let directCCT: Double?
    public var directXY: SIMD2<Double>? { Chromaticity.xy(directXYZ) }
    public var modeledXY: SIMD2<Double>? { Chromaticity.xy(modeledXYZ) }
    public var modeledCCT: Double? { modeledXY.flatMap(I1ProfilerColorimetry.correlatedColorTemperature) }
    public var chromaticityDifference: Double? {
        guard let directXY, let modeledXY else { return nil }
        return Chromaticity.deltaUVPrime(directXY, modeledXY)
    }

    init?(reading: NativeMeterReading, directCCT: Double?) {
        guard reading.spectralGrid == .standard, reading.slitFunctionID == nil,
              NativeI1Pro3Plus.displayLuminanceRange.contains(reading.photometricY),
              let modeledXYZ = I1ProfilerColorimetry.emissiveXYZ(spectrum: reading.spectrum),
              let xy = Chromaticity.xy(reading.standardXYZ ?? reading.xyz) else { return nil }
        self.directXYZ = reading.standardXYZ ?? reading.xyz
        self.modeledXYZ = modeledXYZ
        self.directCCT = reading.standardXYZ == nil ? directCCT : NativeObserver.standard.temperature(for: xy)
    }
}

/// An independent model of the i1Profiler display colorimetry path, starting at the reported spectrum.
public enum I1ProfilerColorimetry {
    /// CIE 167:2005, §9.2.4 and Table V. Sprague's fifth-order polynomial uses six samples.
    private static let spragueTerms: [[Double]] = [
        [2, -16, 0, 16, -2, 0],
        [-1, 16, -30, 16, -1, 0],
        [-9, 39, -70, 66, -33, 7],
        [13, -64, 126, -124, 61, -12],
        [-5, 25, -50, 50, -25, 5]
    ]
    private static let endpointTerms: [[Double]] = [
        [884, -1960, 3033, -2648, 1080, -180],
        [508, -540, 488, -367, 144, -24],
        [-24, 144, -367, 488, -540, 508],
        [-180, 1080, -2648, 3033, -1960, 884]
    ]
    private static let spragueWeights: [[Double]] = (0..<10).map { offset in
        let t = Double(offset) / 10
        return (0..<6).map { sample in
            let polynomial = spragueTerms.reversed().reduce(0.0) { $0 * t + $1[sample] }
            return (sample == 2 ? 1 : 0) + t * polynomial / 24
        }
    }

    private static func weightedSum(_ weights: [Double], _ samples: ArraySlice<Double>) -> Double {
        zip(weights, samples).reduce(0) { $0 + $1.0 * $1.1 }
    }

    public static func emissiveXYZ(spectrum: [Double]) -> SIMD3<Double>? {
        guard let xyz = integratedEmissiveXYZ(spectrum: spectrum), Chromaticity.xy(xyz) != nil else { return nil }
        return xyz
    }

    // Chart captures also retain signed and zero readings below the meter's usable range.
    static func integratedEmissiveXYZ(spectrum: [Double]) -> SIMD3<Double>? {
        let grid = NativeSpectralGrid.standard
        guard spectrum.count == grid.sampleCount, spectrum.allSatisfy(\.isFinite),
              let first = spectrum.first, let last = spectrum.last,
              let observer = try? CIE1931.curves.get() else { return nil }
        let before = endpointTerms.prefix(2).map { weightedSum($0, spectrum.prefix(6)) / 209 }
        let after = endpointTerms.suffix(2).map { weightedSum($0, spectrum.suffix(6)) / 209 }
        let samples = before + spectrum + after
        let firstBand = Int(grid.startNanometers), lastBand = Int(grid.endNanometers)
        var sum = SIMD3<Double>.zero
        var equalEnergy = SIMD3<Double>.zero
        for row in observer.dropLast() {
            let nm = Int(row[0])
            let observerValue = SIMD3(row[1], row[2], row[3])
            let power: Double
            if nm <= firstBand {
                power = first
            } else if nm >= lastBand {
                power = last
            } else {
                let band = (nm - firstBand) / 10
                let offset = (nm - firstBand) % 10
                power = weightedSum(spragueWeights[offset], samples[band..<(band + 6)])
            }
            sum += power * observerValue
            equalEnergy += observerValue
        }
        // Prism normalizes to equal energy and applies this scale to the emissive channels.
        let xyz = 68.3 * sum / equalEnergy
        return xyz.allFinite ? xyz : nil
    }

    public static func correlatedColorTemperature(xy: SIMD2<Double>) -> Double? {
        guard xy.x >= 0, xy.x + xy.y <= 1,
              let uv = Chromaticity.uv1960(x: xy.x, y: xy.y) else { return nil }
        for (first, second) in zip(isotherms, isotherms.dropFirst()) {
            let a = first.distance(to: uv), b = second.distance(to: uv)
            if a == 0 { return first.mired > 0 ? 1_000_000 / first.mired : nil }
            if b == 0 { return 1_000_000 / second.mired }
            if (a < 0) != (b < 0) {
                let mired = first.mired + (second.mired - first.mired) * a / (a - b)
                return mired > 0 ? 1_000_000 / mired : nil
            }
        }
        return nil
    }

    private struct Isotherm {
        let mired: Double
        let u: Double
        let v: Double
        let slope: Double

        func distance(to uv: SIMD2<Double>) -> Double {
            (uv.y - v - slope * (uv.x - u)) / hypot(1, slope)
        }
    }

    // Robertson (1968), Table II, https://doi.org/10.1364/JOSA.58.001528.
    // Prism retains 0.24702 in the 325 mired row of the original table.
    private static let isotherms = [
        (0.0, 0.18006, 0.26352, -0.24341), (10, 0.18066, 0.26589, -0.25479),
        (20, 0.18133, 0.26846, -0.26876), (30, 0.18208, 0.27119, -0.28539),
        (40, 0.18293, 0.27407, -0.30470), (50, 0.18388, 0.27709, -0.32675),
        (60, 0.18494, 0.28021, -0.35156), (70, 0.18611, 0.28342, -0.37915),
        (80, 0.18740, 0.28668, -0.40955), (90, 0.18880, 0.28997, -0.44278),
        (100, 0.19032, 0.29326, -0.47888), (125, 0.19462, 0.30141, -0.58204),
        (150, 0.19962, 0.30921, -0.70471), (175, 0.20525, 0.31647, -0.84901),
        (200, 0.21142, 0.32312, -1.0182), (225, 0.21807, 0.32909, -1.2168),
        (250, 0.22511, 0.33439, -1.4512), (275, 0.23247, 0.33904, -1.7298),
        (300, 0.24010, 0.34308, -2.0637), (325, 0.24702, 0.34655, -2.4681),
        (350, 0.25591, 0.34951, -2.9641), (375, 0.26400, 0.35200, -3.5814),
        (400, 0.27218, 0.35407, -4.3633), (425, 0.28039, 0.35577, -5.3762),
        (450, 0.28863, 0.35714, -6.7262), (475, 0.29685, 0.35823, -8.5955),
        (500, 0.30505, 0.35907, -11.324), (525, 0.31320, 0.35968, -15.628),
        (550, 0.32129, 0.36011, -23.325), (575, 0.32931, 0.36038, -40.770),
        (600, 0.33724, 0.36051, -116.45)
    ].map { Isotherm(mired: $0.0, u: $0.1, v: $0.2, slope: $0.3) }
}
