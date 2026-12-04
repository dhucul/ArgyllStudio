import Foundation

public enum ReflectiveCondition: String, CaseIterable, Identifiable, Codable, Sendable {
    case m0 = "M0", m1 = "M1", m2 = "M2", m3 = "M3"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .m0: return "M0 · Legacy UV included"
        case .m1: return "M1 · D50 UV included"
        case .m2: return "M2 · UV cut"
        case .m3: return "M3 · Polarized UV cut"
        }
    }
    public var usesPolarizer: Bool { self == .m3 }
    public var apertureName: String { usesPolarizer ? "polarizing insert" : "standard aperture" }
}

public enum ReflectiveAperture: Equatable, Sendable {
    case standard, polarizer, standardReference, polarizerOnTile, unrecognized

    init(sensor: UInt8) {
        switch sensor {
        case 1: self = .standard
        case 2: self = .polarizer
        case 5: self = .standardReference
        case 6: self = .polarizerOnTile
        default: self = .unrecognized
        }
    }

    public var description: String {
        switch self {
        case .standard: return "Standard aperture detected"
        case .polarizer: return "Polarizing insert detected"
        case .standardReference: return "Standard reference position detected"
        case .polarizerOnTile: return "Polarizing insert on calibration tile"
        case .unrecognized: return "No supported aperture detected"
        }
    }

    public func accepts(_ condition: ReflectiveCondition, onTile: Bool) -> Bool {
        if condition.usesPolarizer { return self == (onTile ? .polarizerOnTile : .polarizer) }
        return self == (onTile ? .standardReference : .standard)
    }
}

public struct ReflectiveCalibrationRequired: LocalizedError {
    public var errorDescription: String? {
        "Recalibrate the i1Pro 3 Plus on its matching white tile before taking another swatch reading."
    }
}

public struct ReflectiveSwatchReading: Encodable, Identifiable, Sendable {
    public static let startNanometers = NativeSpectralGrid.standard.startNanometers
    public static let spacingNanometers = NativeSpectralGrid.standard.spacingNanometers
    static let bandCount = NativeSpectralGrid.standard.sampleCount

    public let id = UUID()
    public let date = Date()
    public let condition: ReflectiveCondition
    public let relativeXYZ: SIMD3<Double>
    public let lab: SIMD3<Double>
    public let reflectance: [Double]
    public let slitFunctionID: String?

    static func normalize(swatch: [Double], white: [Double], tile: [Double]) throws -> [Double] {
        let count = bandCount
        guard swatch.count == count, white.count == count, tile.count == count,
              swatch.allSatisfy(\.isFinite), white.allSatisfy({ $0.isFinite && $0 > 0 }),
              tile.allSatisfy({ (0.2...1.1).contains($0) }) else {
            throw ArgumentError.invalid("The meter returned invalid reflective spectral data.")
        }
        return swatch.indices.map { max(0, swatch[$0] / white[$0] * tile[$0]) }
    }

    init(spectrum: [Double], condition: ReflectiveCondition, slitFunctionID: String? = nil) throws {
        guard spectrum.count == Self.bandCount, spectrum.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw ArgumentError.invalid("The swatch reflectance spectrum is invalid.")
        }
        let (weights, white) = try Self.d50Observer.get()
        var xyz = SIMD3<Double>.zero
        for (wavelength, weight) in weights {
            // At the ends of the measured spectrum use the nearest measured band.
            let band = min(Double(spectrum.count - 1), max(0, (wavelength - Self.startNanometers) / Self.spacingNanometers))
            let index = min(spectrum.count - 2, Int(band))
            let sample = spectrum[index] + (band - Double(index)) * (spectrum[index + 1] - spectrum[index])
            xyz += sample * weight
        }
        let normalized = xyz / white
        let values = SIMD3(Self.labCurve(normalized.x), Self.labCurve(normalized.y), Self.labCurve(normalized.z))
        self.relativeXYZ = xyz * (100 / white.y)
        self.lab = SIMD3(116 * values.y - 16, 500 * (values.x - values.y), 200 * (values.y - values.z))
        self.reflectance = spectrum
        self.condition = condition
        self.slitFunctionID = slitFunctionID
    }

    private static func labCurve(_ value: Double) -> Double {
        let delta = 6.0 / 29.0
        return value > delta * delta * delta ? cbrt(value) : value / (3 * delta * delta) + 4.0 / 29.0
    }

    // CIE DS etgmuqt5, CC BY-SA 4.0. The resource is the unmodified 1 nm illuminant table.
    private static let d50Observer: Result<([(Double, SIMD3<Double>)], SIMD3<Double>), Error> = Result {
        guard let url = Bundle.module.url(forResource: "CIE_std_illum_D50", withExtension: "csv") else {
            throw ArgumentError.invalid("The CIE D50 illuminant dataset is missing.")
        }
        var illuminant: [Double: Double] = [:]
        for line in try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline) {
            let row = line.split(separator: ",").compactMap { Double($0) }
            guard row.count == 2, row.allSatisfy(\.isFinite), row[1] >= 0,
                  illuminant.updateValue(row[1], forKey: row[0]) == nil else {
                throw ArgumentError.invalid("The CIE D50 illuminant dataset is invalid.")
            }
        }
        let weights = try CIE1931.curves.get().map { row in
            guard let intensity = illuminant[row[0]] else {
                throw ArgumentError.invalid("The CIE D50 illuminant dataset has a missing wavelength.")
            }
            return (row[0], intensity * SIMD3(row[1], row[2], row[3]))
        }
        let white = weights.reduce(SIMD3<Double>.zero) { $0 + $1.1 }
        guard white.x > 0, white.y > 0, white.z > 0 else {
            throw ArgumentError.invalid("The CIE D50 reference white is invalid.")
        }
        return (weights, white)
    }
}
