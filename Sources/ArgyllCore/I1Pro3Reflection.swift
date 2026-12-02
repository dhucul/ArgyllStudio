import Foundation

struct I1Pro3ReflectiveSignal {
    let spectrum: [Double]
    let lamp: [Double]

    func corrected(to reference: Self, bands: [Double]) throws -> [Double] {
        try spectrum.indices.map { band in
            guard bands[band] > 1 else { return 0 }
            let change = reference.lamp[band] / lamp[band]
            guard (0.5...2).contains(change) else { throw ReflectiveCalibrationRequired() }
            return spectrum[band] * change
        }
    }
}

struct I1Pro3ReflectiveCapture {
    let visible: I1Pro3ReflectiveSignal?
    let ultraviolet: I1Pro3ReflectiveSignal
    let peak: Double
}

/// The meter stores the response of both illuminations on its factory white reference, and
/// per-band models for the fluorescence excited by each standard measurement condition.
struct I1Pro3ReflectanceModel {
    let visibleWhite: [Double]
    let ultravioletWhite: [Double]
    let radianceGain: [Double]
    let reflectedUV: [Double]
    let fluorescenceShape: [Double]
    let legacyWeight: [Double]
    let daylightWeight: [Double]
    let cutoffWeight: [Double]

    func validate() throws {
        guard visibleWhite.allSatisfy({ $0.isFinite && $0 >= 0 }),
              ultravioletWhite.allSatisfy({ $0.isFinite && $0 > 1 }),
              [reflectedUV, fluorescenceShape, legacyWeight, daylightWeight, cutoffWeight]
                .allSatisfy({ $0.allSatisfy(\.isFinite) }),
              fluorescenceShape.dropFirst(7).prefix(9).contains(where: { $0 > 0 }) else {
            throw ArgumentError.invalid("The meter’s factory UV calibration data is invalid.")
        }
    }

    func spectrum(visible: [Double], ultraviolet: [Double], tile: [Double],
                  condition: ReflectiveCondition) throws -> [Double] {
        let conditionWeight: [Double]?
        switch condition {
        case .m0: conditionWeight = legacyWeight
        case .m1: conditionWeight = daylightWeight
        case .m2: conditionWeight = nil
        case .m3: throw ArgumentError.invalid("M3 requires a polarized capture.")
        }
        // Put both exposures on the same radiometric scale. The white references below
        // 420 nm come from the UV exposure, where the visible lamp has little useful signal.
        let combined = tile.indices.map { band in
            (visible[band] + ultraviolet[band]) * tile[band] / (visibleWhite[band] + ultravioletWhite[band])
        }
        let excess = tile.indices.map { band in
            (ultraviolet[band] - visible[band]) * radianceGain[band] - reflectedUV[band] * combined[band]
        }

        // Fit the factory fluorescence shape in the range where both lamps produce adequate
        // signal. This regularizes the short-wave bands where separating reflection and
        // fluorescence by direct division is poorly conditioned.
        let overlap = 7..<16
        let basis = cutoffWeight.indices.map { band in
            fluorescenceShape[band] * (1 - cutoffWeight[band] * reflectedUV[band])
        }
        let energy = overlap.reduce(0.0) { $0 + basis[$1] * basis[$1] }
        guard energy > 0 else { throw ArgumentError.invalid("The factory fluorescence model is degenerate.") }
        let amplitude = max(0, overlap.reduce(0.0) { $0 + basis[$1] * excess[$1] } / energy)
        let estimatedUVSignal = amplitude * overlap.reduce(0.0) { $0 + fluorescenceShape[$1] }
        // Near the noise floor the UV difference is dominated by small lamp and detector offsets.
        let confidence = min(1, max(0, (estimatedUVSignal - 10) / 20))

        return tile.indices.map { band in
            let separation = 1 - cutoffWeight[band] * reflectedUV[band]
            let inferred = separation >= 0.25 ? excess[band] / separation : amplitude * fluorescenceShape[band]
            let fluorescence = max(0, inferred) * confidence
            let uvCut = max(0, combined[band] - cutoffWeight[band] * fluorescence)
            return uvCut + max(0, (conditionWeight?[band] ?? 0) * fluorescence)
        }
    }
}

struct I1Pro3LampModel {
    private let terms: [[[Double]]]

    init(visible: Bool, float: (Int) -> Double, byte: (Int) -> UInt8) {
        // Six light-monitor channels use a line and two telemetry channels use a quadratic.
        // The packed weights following each polynomial are stored as fractions of 255.
        let start = visible ? 0x1e74 : 0x1334
        let offsets = [start + 0x96c, start + 0x798] + (0..<6).map { start + $0 * 0x144 }
        terms = offsets.enumerated().map { channel, offset in
            let degree = channel < 2 ? 2 : 1
            return (0..<36).map { band in
                let weight = Double(byte(offset + (degree + 1) * 144 + band)) / 255
                return (0...degree).map { weight * float(offset + $0 * 144 + band * 4) }
            }
        }
    }

    func spectrum(telemetry: [Double]) -> [Double] {
        (0..<36).map { band in
            zip(terms, telemetry).reduce(0.0) { result, pair in
                let (channel, value) = pair
                return result + channel[band].reversed().reduce(0.0) { $0 * value + $1 }
            }
        }
    }
}
