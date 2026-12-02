import Foundation

public struct NativeAmbientReading: Encodable, Identifiable, Sendable {
    // Conservative app reporting floor for colour derived from a weak spectrum.
    private static let minimumColourIlluminanceLux = 1.0

    public let id = UUID()
    public let date = Date()
    public let illuminanceLux: Double
    public let chromaticityX: Double?
    public let chromaticityY: Double?
    public let colourTemperatureKelvin: Double?
    public let spectralIrradiance: [Double]
    public var isBelowColourReportingFloor: Bool { illuminanceLux < Self.minimumColourIlluminanceLux }

    init(spectrum: [Double]) throws {
        let xyz = try CIE1931.tristimulus(spectrum: spectrum, grid: .standard)
        let total = xyz.x + xyz.y + xyz.z
        let xy = xyz.y >= Self.minimumColourIlluminanceLux && xyz.x >= 0 && xyz.z >= 0 && total.isFinite
            ? SIMD2(xyz.x, xyz.y) / total : nil
        illuminanceLux = max(0, xyz.y)
        chromaticityX = xy?.x
        chromaticityY = xy?.y
        colourTemperatureKelvin = xy.flatMap { CorrelatedColorTemperature.kelvin(for: $0) }
        spectralIrradiance = spectrum
    }
}
