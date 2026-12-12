import CryptoKit
import Foundation

public struct NativeObserver: Sendable {
    static let hashKeyword = "ARGYLLSTUDIO_OBSERVER_SHA256"
    public struct Identity: Codable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let sha256: String

        public var isStandard: Bool { id == CIEObserver.cie1931.rawValue }
    }

    public static let standard = NativeObserver(
        identity: Identity(id: CIEObserver.cie1931.rawValue, name: CIEObserver.cie1931.title,
                           sha256: "fa663e3535a7e0763a745993a1f0a192eb0275ac46ad2d1befd7626841e713c1"),
        file: nil, rows: [], temperatureModel: nil
    )
    public static let builtInChoices: [CIEObserver] = [.cie1931, .cie2015Two, .cie2015Ten]
    private static let twoDegree = Result { try load(.cie2015Two, resource: "CIE2015-2") }
    private static let tenDegree = Result { try load(.cie2015Ten, resource: "CIE2015-10") }

    public let identity: Identity
    public let file: ObserverFile?
    private let rows: [[Double]]
    private let temperatureModel: CorrelatedColorTemperature?

    public static func resolve(_ selection: String, file: ObserverFile? = nil) throws -> Self {
        switch selection {
        case CIEObserver.cie1931.rawValue: return standard
        case CIEObserver.cie2015Two.rawValue: return try twoDegree.get()
        case CIEObserver.cie2015Ten.rawValue: return try tenDegree.get()
        case ObserverFile.appleSelection, ObserverFile.customSelection:
            guard let file else { throw ArgumentError.invalid("Import the observer’s wavelength and X/Y/Z sensitivity tables before using Direct USB.") }
            let name = selection == ObserverFile.appleSelection ? "Apple CMF 2026" : "Custom CMF · " + file.originalName
            return try make(Identity(id: selection, name: name, sha256: file.sha256), document: file.document(), file: file)
        default: throw ArgumentError.invalid("Choose CIE 1931, CIE 2015, or an imported observer for Direct USB.")
        }
    }

    public func matches(_ other: Identity) -> Bool { identity.id == other.id && identity.sha256 == other.sha256 }

    private static func load(_ observer: CIEObserver, resource: String) throws -> Self {
        guard let url = Bundle.module.url(forResource: resource, withExtension: "csv") else {
            throw ArgumentError.invalid("The bundled \(observer.title) observer is missing.")
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let document = try CMFDocument(text: String(decoding: data, as: UTF8.self), csv: true)
        return try make(Identity(id: observer.rawValue, name: observer.title, sha256: digest), document: document, file: nil)
    }

    static func validateImportedCoverage(_ document: CMFDocument) throws {
        let grid = NativeSpectralGrid.standard
        guard document.wavelengths[0] <= grid.startNanometers, document.wavelengths.last! >= grid.endNanometers else {
            throw ArgumentError.invalid("Direct USB observer tables must cover the meter’s full 380–730 nm wavelength range.")
        }
    }

    private static func make(_ identity: Identity, document: CMFDocument, file: ObserverFile?) throws -> Self {
        if file != nil { try validateImportedCoverage(document) }
        let rows = document.wavelengths.indices.map { i in
            [document.wavelengths[i]] + document.curves.map { $0[i] / document.normalization }
        }
        guard rows.allSatisfy({ $0.allSatisfy(\.isFinite) }) else {
            throw ArgumentError.invalid("Observer sensitivities must have a finite scale.")
        }
        return Self(identity: identity, file: file, rows: rows, temperatureModel: CorrelatedColorTemperature(rows: rows))
    }

    func samples() throws -> [[Double]] { identity.isStandard ? try CIE1931.curves.get() : rows }

    func tristimulus(spectrum: [Double], grid: NativeSpectralGrid) throws -> SIMD3<Double> {
        if identity.isStandard { return try CIE1931.tristimulus(spectrum: spectrum, grid: grid) }
        guard spectrum.count == grid.sampleCount, spectrum.allSatisfy(\.isFinite) else {
            throw ArgumentError.invalid("The meter produced an invalid spectrum.")
        }
        let gridStep = grid.spacingNanometers
        var xyz = SIMD3<Double>.zero
        var band = 0
        var curve = 0
        while band < spectrum.count - 1, curve < rows.count - 1 {
            let s0 = grid.startNanometers + Double(band) * gridStep
            let s1 = grid.startNanometers + Double(band + 1) * gridStep
            let first = rows[curve], second = rows[curve + 1]
            let left = max(s0, first[0]), right = min(s1, second[0])
            if left < right {
                let slope = (spectrum[band + 1] - spectrum[band]) / (s1 - s0)
                let a = spectrum[band] + (left - s0) * slope
                let b = spectrum[band] + (right - s0) * slope
                let start = SIMD3(first[1], first[2], first[3])
                let delta = SIMD3(second[1], second[2], second[3]) - start
                let c0 = start + ((left - first[0]) / (second[0] - first[0])) * delta
                let c1 = start + ((right - first[0]) / (second[0] - first[0])) * delta
                // Exact integral of the product of two linear functions.
                xyz += (0.683 * (right - left) / 6) * ((2 * a + b) * c0 + (a + 2 * b) * c1)
            }
            if s1 <= second[0] { band += 1 }
            if second[0] <= s1 { curve += 1 }
        }
        guard xyz.allFinite else { throw ArgumentError.invalid("The observer produced a nonfinite measurement.") }
        return xyz
    }

    func reweight(_ standard: NativeMeterReading) throws -> NativeMeterReading {
        if identity.isStandard { return standard }
        guard let grid = standard.spectralGrid else {
            throw ArgumentError.invalid("This observer requires a spectrum from the i1Pro 3 Plus.")
        }
        let xyz = try tristimulus(spectrum: standard.spectrum, grid: grid)
        return NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z, spectrum: standard.spectrum, spectralGrid: grid,
                                  minimumChromaticityLuminance: standard.minimumChromaticityLuminance,
                                  slitFunctionID: standard.slitFunctionID, slitCorrectionApplied: standard.slitCorrectionApplied ?? true,
                                  observer: identity, standardXYZ: standard.xyz)
    }

    public func temperature(for xy: SIMD2<Double>) -> Double? {
        (temperatureModel ?? CorrelatedColorTemperature.standard)?.kelvin(for: xy)
    }

    public func whiteChromaticity(_ whitePoint: MonitorWhitePoint) throws -> SIMD2<Double>? {
        guard !identity.isStandard, whitePoint != .native else { return nil }
        if identity.id == ObserverFile.appleSelection, whitePoint == .d65 { return SIMD2(0.3144, 0.3302) }
        let illuminant = try Self.daylight(whitePoint)
        var xyz = SIMD3<Double>.zero
        // Sample both curves at 1 nm. Interpolate imported tables at their native knots.
        var upper = 1
        for (wavelength, power) in illuminant where wavelength >= rows[0][0] && wavelength <= rows.last![0] {
            while upper < rows.count - 1 && wavelength > rows[upper][0] { upper += 1 }
            let a = rows[upper - 1], b = rows[upper]
            let start = SIMD3(a[1], a[2], a[3]), end = SIMD3(b[1], b[2], b[3])
            xyz += power * (start + (end - start) * ((wavelength - a[0]) / (b[0] - a[0])))
        }
        guard let xy = Chromaticity.xy(xyz) else {
            throw ArgumentError.invalid("The observer has no usable response for the selected daylight white.")
        }
        return xy
    }

    static func daylight(_ whitePoint: MonitorWhitePoint) throws -> [(Double, Double)] {
        let resource: String
        switch whitePoint {
        case .d50: resource = "CIE_std_illum_D50"
        case .d55: resource = "CIE_illum_D55"
        case .d65: resource = "CIE_std_illum_D65"
        case .native: throw ArgumentError.invalid("Display white does not use a reference illuminant.")
        }
        guard let url = Bundle.module.url(forResource: resource, withExtension: "csv") else {
            throw ArgumentError.invalid("The bundled \(whitePoint.rawValue) illuminant is missing.")
        }
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map { row in
            let values = row.split(separator: ",").compactMap { Double($0) }
            guard values.count == 2, values.allSatisfy(\.isFinite), values[1] >= 0 else {
                throw ArgumentError.invalid("The bundled illuminant has invalid spectral data.")
            }
            return (values[0], values[1])
        }
    }
}

extension SIMD3 where Scalar == Double {
    var allFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}
