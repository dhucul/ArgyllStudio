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
    public let slitFunctionID: String?
    public let slitCorrectionApplied: Bool?
    public let observer: NativeObserver.Identity
    public var isBelowColourReportingFloor: Bool { illuminanceLux < Self.minimumColourIlluminanceLux }

    init(spectrum: [Double], slitFunction: SlitFunction? = nil, observer: NativeObserver = .standard) throws {
        try slitFunction?.validate(mode: .ambient)
        let grid = slitFunction?.mode.grid ?? .standard
        let baseline = try CIE1931.tristimulus(spectrum: spectrum, grid: grid)
        let photometric: SIMD3<Double>
        if let slitFunction, baseline.y >= Self.minimumColourIlluminanceLux {
            spectralIrradiance = try slitFunction.corrected(spectrum)
            photometric = try CIE1931.tristimulus(spectrum: spectralIrradiance, grid: grid)
        } else {
            spectralIrradiance = spectrum
            photometric = baseline
        }
        let xyz = observer.identity.isStandard ? photometric : try observer.tristimulus(spectrum: spectralIrradiance, grid: grid)
        let xy = photometric.y >= Self.minimumColourIlluminanceLux ? Chromaticity.xy(xyz) : nil
        illuminanceLux = max(0, photometric.y)
        chromaticityX = xy?.x
        chromaticityY = xy?.y
        colourTemperatureKelvin = xy.flatMap(observer.temperature)
        self.observer = observer.identity
        slitFunctionID = slitFunction?.identifier
        slitCorrectionApplied = slitFunction.map { _ in baseline.y >= Self.minimumColourIlluminanceLux }
    }
}
