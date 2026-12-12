import Foundation

package enum TileCalibrationError: LocalizedError {
    case storage(String), configuration(String), connection(String), reference(String)

    package var errorDescription: String? {
        switch self {
        case let .storage(message), let .configuration(message), let .connection(message), let .reference(message):
            return message
        }
    }
}

struct WavelengthFit: Encodable, Sendable {
    // Studio quality limit, expressed as a fraction of peak signal, not mean square.
    static let maximumNormalizedRMS = 0.03

    let shift: Double
    let normalizedRMS: Double
    let peak: Double
    let widthNM: Double

    func validateShape() throws {
        guard (0...Self.maximumNormalizedRMS).contains(normalizedRMS) else {
            let score = String(format: "%.2f%%", normalizedRMS * 100)
            let limit = String(format: "%.0f%%", Self.maximumNormalizedRMS * 100)
            throw TileCalibrationError.reference("The wavelength reference shape differs from the factory curve (RMS error \(score), limit \(limit)). Fully open the matching tile’s cover, reseat the meter and calibrate again.")
        }
    }
}

/// One wavelength/dark attempt. Retain unmodified USB packets even if decoding or validation fails.
struct TileCalibrationTrace: Encodable {
    struct Burst: Encodable {
        let ticks: UInt32
        let count: Int
        let led: Bool
        let frames: Data
    }

    let schemaVersion = 1
    let calibrationID = UUID()
    let started = Date()
    let maximumNormalizedRMS = WavelengthFit.maximumNormalizedRMS
    let serial: UInt32
    let sensor: UInt8
    let secondsPerTick: Double
    let reference: [Double]
    let linearity: [Double]
    let reflectiveWavelengths: [Double]
    let emissiveWavelengths: [Double]
    let nominalWidth: Double
    let widthTolerance: Double
    let maximumWavelengthError: Double
    var bursts: [Burst] = []
    var fits: [WavelengthFit] = []
    var temperature: Double?
    var acceptedShift: Double?
    var failure: String?

    func save(in directory: URL?) throws {
        guard let directory else { return }
        let name = "tile-calibration-\(calibrationID.uuidString).json"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if failure != nil {
            encoder.nonConformingFloatEncodingStrategy = .convertToString(
                positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        }
        do {
            try encoder.encode(self).write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            throw TileCalibrationError.storage("Could not save \(name). Check the session folder and free disk space. \(error.localizedDescription)")
        }
    }
}
