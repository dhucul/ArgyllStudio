import CryptoKit
import Foundation

public struct SlitFunctionComparison: Encodable, Sendable {
    public let baseline: NativeMeterReading
    public let corrected: NativeMeterReading
    public let profileSHA256: String
    public let algorithmVersion = SlitFunction.algorithmVersion
    public let observer: String

    init(spectrum: [Double], slit: SlitFunction, observer: NativeObserver = .standard,
         acquisition: DisplayAcquisition? = nil) throws {
        let standard = try CIE1931.reading(spectrum: spectrum, grid: .fine)
        baseline = try observer.reweight(standard).recorded(with: acquisition)
        corrected = try observer.reweight(slit.emissiveReading(baseline: standard)).recorded(with: acquisition)
        profileSHA256 = slit.sha256
        self.observer = observer.identity.name
    }
}

/// Effective spectral response for one meter and one calibrated measurement path.
public struct SlitFunction: Sendable {
    public enum Mode: String, CaseIterable, Codable, Sendable {
        case emissive, ambient
        case m0 = "M0", m1 = "M1", m2 = "M2", m3 = "M3"

        public init(condition: ReflectiveCondition) {
            switch condition {
            case .m0: self = .m0
            case .m1: self = .m1
            case .m2: self = .m2
            case .m3: self = .m3
            }
        }

        public var grid: NativeSpectralGrid {
            self == .emissive || self == .ambient ? .fine : .standard
        }
    }

    public static let algorithmVersion = 2
    static let keyword = "ARGYLLSTUDIO_SLIT_FUNCTION"
    public let meterSerial: UInt32
    public let sha256: String
    public let mode: Mode
    public var identifier: String { "v\(Self.algorithmVersion):\(sha256)" }
    private let columns: [[Tap]]
    private let step: Double

    private struct Document: Decodable {
        let version: Int
        let meterSerial: UInt32
        let mode: Mode?
        let offsetStepNanometers: Double
        let lines: [Line]
    }

    private struct Line: Decodable {
        let wavelengthNanometers: Double
        let response: [Double]
    }

    private struct Tap: Sendable {
        let band: Int
        let weight: Double
    }

    private static let penalty = 0.02

    public static func isIdentifier(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].first == "v", let version = Int(parts[0].dropFirst()), version > 0 else {
            return false
        }
        return parts[1].count == 64 && parts[1].allSatisfy { "0123456789abcdef".contains($0) }
    }

    public init(data: Data) throws {
        guard let document = try? JSONDecoder().decode(Document.self, from: data),
              document.version == 1, document.meterSerial > 0 else {
            throw ArgumentError.invalid("Use a version 1 slit-function JSON file with the meter serial and a supported measurement mode.")
        }
        let mode = document.mode ?? .emissive
        let grid = mode.grid
        guard abs(document.offsetStepNanometers - grid.spacingNanometers) < 0.000001 else {
            throw ArgumentError.invalid("The \(mode.rawValue) slit profile requires \(grid == .fine ? "10/3" : "10") nm response spacing.")
        }
        let lines = document.lines
        guard lines.count >= 2, let first = lines.first, let last = lines.last,
              (3..<grid.sampleCount).contains(first.response.count), !first.response.count.isMultiple(of: 2),
              first.wavelengthNanometers > 0, first.wavelengthNanometers <= grid.startNanometers,
              last.wavelengthNanometers >= grid.endNanometers,
              zip(lines, lines.dropFirst()).allSatisfy({ $0.wavelengthNanometers < $1.wavelengthNanometers }) else {
            throw ArgumentError.invalid("Supply wavelength-ordered line responses spanning 380–730 nm with equal, odd sample counts.")
        }
        let width = first.response.count
        let normalized: [[Double]] = try lines.map { line in
            let sum = line.response.reduce(0, +)
            guard line.wavelengthNanometers.isFinite, line.response.count == width, sum.isFinite, sum > 0,
                  line.response.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw ArgumentError.invalid("Each slit-function response must contain finite, nonnegative samples with positive area.")
            }
            return line.response.map { $0 / sum }
        }

        var rowSums = [Double](repeating: 0, count: grid.sampleCount)
        var upper = 1
        let responseColumns: [[Tap]] = (0..<grid.sampleCount).map { band in
            let wavelength = grid.startNanometers + Double(band) * grid.spacingNanometers
            while upper < lines.count - 1 && wavelength > lines[upper].wavelengthNanometers { upper += 1 }
            let low = lines[upper - 1].wavelengthNanometers
            let fraction = (wavelength - low) / (lines[upper].wavelengthNanometers - low)
            return (0..<width).compactMap { offset in
                let destination = band + offset - width / 2
                guard rowSums.indices.contains(destination) else { return nil }
                let weight = normalized[upper - 1][offset] * (1 - fraction) + normalized[upper][offset] * fraction
                rowSums[destination] += weight
                return weight > 0 ? Tap(band: destination, weight: weight) : nil
            }
        }
        let squaredNormBound: Double
        if grid == .standard {
            // Reflectance is a ratio to the white reference. Normalize each observed band
            // by its in-range response so a wavelength-independent ratio stays constant.
            guard rowSums.allSatisfy({ $0 > 0 }) else {
                throw ArgumentError.invalid("The swatch slit profile must cover every band of the 10 nm grid.")
            }
            let normalizedColumns = responseColumns.map { column in
                column.map { Tap(band: $0.band, weight: $0.weight / rowSums[$0.band]) }
            }
            columns = normalizedColumns
            // The row sums are one, so the largest column sum bounds the squared norm.
            squaredNormBound = normalizedColumns.lazy.map { $0.reduce(0.0) { $0 + $1.weight } }.max() ?? 0
        } else {
            columns = responseColumns
            // The columns sum to at most one after clipping to the measured range.
            squaredNormBound = rowSums.max() ?? 0
        }
        step = 1 / (squaredNormBound + Self.penalty)
        meterSerial = document.meterSerial
        sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        self.mode = mode
    }

    public func validate(mode: Mode) throws {
        guard self.mode == mode else {
            throw ArgumentError.invalid("The slit profile is for \(self.mode.rawValue). Choose a profile measured in \(mode.rawValue) mode.")
        }
    }

    public func validate(meterSerial: UInt32, mode: Mode = .emissive) throws {
        try validate(mode: mode)
        guard self.meterSerial == meterSerial else {
            throw ArgumentError.invalid("The slit function is for meter \(self.meterSerial). The connected meter is \(meterSerial).")
        }
    }

    func emissiveReading(spectrum: [Double]) throws -> NativeMeterReading {
        try emissiveReading(baseline: CIE1931.reading(spectrum: spectrum, grid: .fine))
    }

    fileprivate func emissiveReading(baseline: NativeMeterReading) throws -> NativeMeterReading {
        try validate(mode: .emissive)
        // The inverse can rectify signed dark noise into a signal above the meter floor.
        // Keep the original XYZ for below-range patches used by calibration and verification.
        guard NativeI1Pro3Plus.displayLuminanceRange.contains(baseline.y) else {
            return NativeMeterReading(x: baseline.x, y: baseline.y, z: baseline.z, spectrum: baseline.spectrum,
                                      spectralGrid: .fine, minimumChromaticityLuminance: baseline.minimumChromaticityLuminance,
                                      slitFunctionID: identifier, slitCorrectionApplied: false)
        }
        return try CIE1931.reading(spectrum: corrected(baseline.spectrum), grid: .fine, slitFunctionID: identifier)
    }

    func corrected(_ spectrum: [Double]) throws -> [Double] {
        guard spectrum.count == columns.count, spectrum.allSatisfy(\.isFinite) else {
            throw ArgumentError.invalid("Slit-function correction requires a finite spectrum on the profile’s wavelength grid.")
        }
        let scale = spectrum.lazy.map(abs).max() ?? 0
        guard scale > 0 else { return spectrum }
        let measured = spectrum.map { $0 / scale }
        let prior = measured.map { max(0, $0) }
        var estimate = prior
        // Projected gradient solves nonnegative regularized least squares.
        // The penalty limits changes to the measured spectrum in noisy bands.
        for iteration in 0..<200 {
            if iteration.isMultiple(of: 16) { try Task.checkCancellation() }
            var residual = measured.map(-)
            for (value, column) in zip(estimate, columns) {
                for tap in column { residual[tap.band] += value * tap.weight }
            }
            var maxChange = 0.0
            for band in estimate.indices {
                let update = columns[band].reduce(Self.penalty * (estimate[band] - prior[band])) {
                    $0 + residual[$1.band] * $1.weight
                }
                let next = max(0, estimate[band] - step * update)
                maxChange = max(maxChange, abs(next - estimate[band]))
                estimate[band] = next
            }
            if maxChange < 0.0000001 { break }
        }
        return estimate.map { $0 * scale }
    }
}
