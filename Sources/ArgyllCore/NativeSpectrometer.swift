import Foundation
import CMonitorUSB

public enum NativeSpectralGrid: String, CaseIterable, Codable, Sendable {
    case standard
    case fine

    public var startNanometers: Double { 380 }
    public var endNanometers: Double { 730 }
    public var spacingNanometers: Double { self == .standard ? 10 : 10.0 / 3.0 }
    public var sampleCount: Int { self == .standard ? 36 : 106 }
}

public enum NativeDisplayExposure: String, CaseIterable, Identifiable, Codable, Sendable {
    case standard
    case extendedDark

    public var id: String { rawValue }
    public var title: String { self == .standard ? "Standard" : "Extended dark patches" }

    func integrationBudget(for exposure: Double) -> Double {
        // Exposure comes from the detector preview. A long per-frame exposure
        // identifies a dim patch without relying on the display's RGB encoding.
        self == .extendedDark && exposure >= 0.15 ? 6 : 1
    }
}

/// Recorded with the sample so an exposure can be traced after the meter closes.
public enum DisplayAcquisition: Codable, Sendable {
    case spectrometer(calibrationID: UUID, shift: Double, tileTemperature: Double, boardTemperature: Double,
                      previewPeak: Double, ticks: UInt32, seconds: Double, frames: Int, retries: Int, shield: Double)
    case colorimeter(seconds: Double, countFallback: Bool, rates: SIMD3<Double>)
}

public struct NativeMeterReading: Codable, Sendable {
    public let x: Double
    public let y: Double
    public let z: Double
    public let spectrum: [Double]
    public let spectralGrid: NativeSpectralGrid?
    public let minimumChromaticityLuminance: Double
    public let slitFunctionID: String?
    public let slitCorrectionApplied: Bool?
    public let observer: NativeObserver.Identity?
    public let standardXYZ: SIMD3<Double>?
    public let referencePhotometricY: Double?
    public private(set) var acquisition: DisplayAcquisition?

    func recorded(with acquisition: DisplayAcquisition?) -> Self {
        var sample = self
        sample.acquisition = acquisition
        return sample
    }

    public var xyz: SIMD3<Double> { SIMD3(x, y, z) }
    public var photometricY: Double { referencePhotometricY ?? standardXYZ?.y ?? y }

    init(x: Double, y: Double, z: Double, spectrum: [Double], spectralGrid: NativeSpectralGrid? = nil,
         minimumChromaticityLuminance: Double, slitFunctionID: String? = nil, slitCorrectionApplied: Bool = true,
         observer: NativeObserver.Identity? = nil, standardXYZ: SIMD3<Double>? = nil, referencePhotometricY: Double? = nil) {
        self.x = x
        self.y = y
        self.z = z
        self.spectrum = spectrum
        self.spectralGrid = spectralGrid
        self.minimumChromaticityLuminance = minimumChromaticityLuminance
        self.slitFunctionID = slitFunctionID
        self.slitCorrectionApplied = slitFunctionID.map { _ in slitCorrectionApplied }
        self.observer = observer
        self.standardXYZ = standardXYZ
        self.referencePhotometricY = referencePhotometricY
    }

    public var chromaticityX: Double? { chromaticity?.x }
    public var chromaticityY: Double? { chromaticity?.y }

    var chromaticity: SIMD2<Double>? {
        guard photometricY >= minimumChromaticityLuminance,
              spectralGrid == nil || photometricY <= NativeI1Pro3Plus.displayLuminanceRange.upperBound else { return nil }
        return Chromaticity.xy(xyz)
    }
}

public actor NativeI1Pro3Plus {
    package static let calibrationLifetime = Duration.seconds(30 * 60)

    /// X-Rite's specified emissive measurement range on a typical LCD.
    public static let displayLuminanceRange = 0.2...5_000.0

    public struct Identity: Sendable {
        public let serial: UInt32
        public let firmware: String
    }

    public struct CalibrationReport: Sendable {
        public let calibrationID: UUID
        public let wavelengthShifts: [Double]
        public let normalizedRMSErrors: [Double]
        public let temperature: Double

        public var summary: String {
            let shifts = wavelengthShifts.map { String(format: "%.2f", $0) }.joined(separator: ", ")
            let errors = normalizedRMSErrors.map { String(format: "%.2f%%", 100 * $0) }.joined(separator: ", ")
            return "Tile wavelength offsets (detector samples): \(shifts). Board temperature: \(String(format: "%.2f", temperature)) °C. Reference RMS: \(errors). Calibration ID: \(calibrationID)."
        }
    }

    private var usb: MonitorUSB?
    private var factory: I1Pro3Factory?
    private var clock: Double = 0
    private var minimumTicks: UInt32 = 0
    private var calibration: DarkCalibration?
    private var reflectiveWhite: ReflectiveWhiteCalibration?

    private struct ReflectiveWhiteCalibration {
        let polarized: Bool
        let multiplier: Int
        let capture: I1Pro3ReflectiveCapture
    }

    public init() {}

    public func connect() throws -> Identity {
        try Task.checkCancellation()
        close()
        let transport = try MonitorUSB(vendor: 0x0765, product: 0x6009)
        let firmware = [UInt8](try transport.readControl(0x20, length: 56))
        let timing = [UInt8](try transport.readControl(0x21, length: 12))
        guard firmware.count >= 6, timing.count == 12 else { throw invalid("Incomplete meter identification.") }
        let ticks = timing.little32(0)
        let period = Double(Float(bitPattern: timing.little32(8)))
        guard (1...10_000).contains(ticks), (0.000001...0.001).contains(period),
              (0.001...0.020).contains(Double(ticks) * period) else {
            throw TileCalibrationError.configuration("Unsupported meter integration clock.")
        }
        let request = Data([0, 0, 0, 0, 0, 0x40, 0, 0])
        let rawFactory = try transport.exchange(0x24, payload: request, length: 16_384, timeout: 5)
        let factory = try I1Pro3Factory(data: rawFactory)
        let chip = try transport.readControl(0x26, length: 8)
        guard chip == factory.chipID else { throw TileCalibrationError.configuration("Factory calibration belongs to a different meter.") }
        try Task.checkCancellation()
        self.usb = transport
        self.factory = factory
        minimumTicks = ticks
        clock = period
        return Identity(serial: factory.serial, firmware: "\(firmware[0]).\(firmware[1])")
    }

    @discardableResult
    public func calibrate(diagnosticsDirectory: URL? = nil) throws -> CalibrationReport {
        try calibrateWavelengthAndDark(tileSensor: 5, diagnosticsDirectory: diagnosticsDirectory)
    }

    private func calibrateWavelengthAndDark(tileSensor: UInt8, diagnosticsDirectory: URL?) throws -> CalibrationReport {
        calibration = nil
        reflectiveWhite = nil
        guard let usb, let factory else { throw invalid("Connect the i1Pro3 Plus first.") }
        guard try adapter(usb) == tileSensor else { throw TileCalibrationError.reference("Place the meter on its matching white calibration tile.") }

        var trace = factory.tileTrace(sensor: tileSensor, clock: clock)
        let result: DarkCalibration
        do {
            result = try acquireTile(usb, factory: factory, trace: &trace)
            try Task.checkCancellation()
        } catch {
            let failure = error
            trace.failure = failure.localizedDescription
            do {
                try trace.save(in: diagnosticsDirectory)
            } catch {
                if failure is CancellationError { throw failure }
                throw TileCalibrationError.storage("\(failure.localizedDescription) \(error.localizedDescription)")
            }
            throw failure
        }
        trace.acceptedShift = result.shift
        try trace.save(in: diagnosticsDirectory)
        try Task.checkCancellation()
        calibration = result
        return CalibrationReport(calibrationID: result.id, wavelengthShifts: trace.fits.map(\.shift),
                                 normalizedRMSErrors: trace.fits.map(\.normalizedRMS), temperature: result.temperature)
    }

    private func acquireTile(_ usb: MonitorUSB, factory: I1Pro3Factory,
                             trace: inout TileCalibrationTrace) throws -> DarkCalibration {
        let shortTicks = minimumTicks
        let longTicks = ticks(for: 2)
        let referenceTicks = ticks(for: factory.referenceExposure)
        let shortCount = min(180, max(16, Int(0.35 / seconds(shortTicks))))
        // Test each dark capture independently. Averaging the two short
        // captures first could hide light entering during only one of them.
        func tileBurst(ticks: UInt32, count: Int, led: Bool = false) throws -> [[Double]] {
            try capture(usb, ticks: ticks, count: count, flags: led ? 0x40 : 0) { bytes in
                trace.bursts.append(.init(ticks: ticks, count: count, led: led, frames: bytes))
            }
        }
        func darkBurst(ticks: UInt32, count: Int) throws -> [Double] {
            let frames = try tileBurst(ticks: ticks, count: count)
            return try factory.darkLimits.average(frames, exposure: seconds(ticks),
                                                  placement: "Reseat the meter on its tile and calibrate again.")
        }
        let short = try darkBurst(ticks: shortTicks, count: shortCount)
        let long = try darkBurst(ticks: longTicks, count: 2)
        // Request separate single-frame LED exposures. The meter can truncate longer illuminated bursts.
        for _ in 0..<3 {
            let dark = try darkBurst(ticks: referenceTicks, count: 4)
            let illuminated = try tileBurst(ticks: referenceTicks, count: 1, led: true)[0]
            guard !illuminated.contains(65_535) else { throw TileCalibrationError.reference("The wavelength reference clipped.") }
            let peak = zip(illuminated.dropFirst(), dark.dropFirst()).map(-)
            let fit = try factory.wavelengthFit(measured: peak)
            trace.fits.append(fit)
        }
        let shortAfter = try darkBurst(ticks: shortTicks, count: shortCount)
        guard try adapter(usb) == trace.sensor else { throw TileCalibrationError.reference("Keep the spectrometer on the calibration tile until calibration completes.") }
        let shortAverage = zip(short, shortAfter).map { ($0 + $1) / 2 }
        let elapsed = seconds(longTicks) - seconds(shortTicks)
        let slopes = zip(long, shortAverage).map { ($0 - $1) / elapsed }
        let offsets = zip(shortAverage, slopes).map { $0 - $1 * seconds(shortTicks) }
        guard offsets[0] > 0 else { throw TileCalibrationError.reference("The dark reference has an invalid shield level.") }
        let temperature = try temperature(usb)
        try Task.checkCancellation()
        trace.temperature = temperature
        let shift = try Self.validatedShift(trace.fits)
        return DarkCalibration(id: trace.calibrationID, offsets: offsets, slopes: slopes, shift: shift,
                               temperature: temperature, created: ContinuousClock.now)
    }

    static func validatedShift(_ fits: [WavelengthFit]) throws -> Double {
        // Repeated exposures can agree perfectly on the same distorted LED shape.
        for fit in fits { try fit.validateShape() }
        return try stableWavelengthShift(fits.map(\.shift))
    }

    static func stableWavelengthShift(_ shifts: [Double]) throws -> Double {
        guard shifts.count == 3, shifts.allSatisfy(\.isFinite) else {
            throw TileCalibrationError.reference("Expected three finite wavelength offsets.")
        }
        let sorted = shifts.sorted()
        // Six 0.02 steps can span slightly more than 0.12 in binary floating point.
        guard sorted[2] - sorted[0] <= 0.12 + 8 * Double.ulpOfOne else {
            throw TileCalibrationError.reference("The tile’s wavelength readings disagree. Reseat the spectrometer on its matching tile and calibrate again.")
        }
        return sorted[1]
    }

    public func measure(grid: NativeSpectralGrid = .standard, slitFunction: SlitFunction? = nil,
                        observer: NativeObserver = .standard, exposure: NativeDisplayExposure = .standard) throws -> NativeMeterReading {
        if let slitFunction {
            try validateSlitFunction(slitFunction, mode: .emissive)
            let spectra = try captureSpectra(includeFine: true, displayExposure: exposure)
            return try observer.reweight(slitFunction.emissiveReading(spectrum: spectra.fine)).recorded(with: spectra.acquisition)
        }
        let spectra = try captureSpectra(includeFine: grid == .fine, displayExposure: exposure)
        let sample = try CIE1931.reading(spectrum: grid == .standard ? spectra.standard : spectra.fine, grid: grid)
        return try observer.reweight(sample).recorded(with: spectra.acquisition)
    }

    public func measureSlitComparison(using slit: SlitFunction, observer: NativeObserver = .standard,
                                      exposure: NativeDisplayExposure = .standard) throws -> SlitFunctionComparison {
        try validateSlitFunction(slit, mode: .emissive)
        let spectra = try captureSpectra(includeFine: true, displayExposure: exposure)
        return try SlitFunctionComparison(spectrum: spectra.fine, slit: slit, observer: observer, acquisition: spectra.acquisition)
    }

    private func validateSlitFunction(_ slit: SlitFunction, mode: SlitFunction.Mode) throws {
        guard let factory else { throw invalid("Connect the i1Pro 3 Plus first.") }
        try slit.validate(meterSerial: factory.serial, mode: mode)
    }

    @discardableResult
    public func calibrateAmbient(diagnosticsDirectory: URL? = nil) throws -> CalibrationReport {
        calibration = nil
        reflectiveWhite = nil
        guard let factory else { throw invalid("Connect the i1Pro 3 Plus first.") }
        _ = try factory.ambientGains()
        return try calibrate(diagnosticsDirectory: diagnosticsDirectory)
    }

    /// Fits the ambient correction after the operator has mounted the matched diffuser.
    /// The i1Pro 3 Plus reports sensor value 5 for both the diffuser and the standard tile.
    public func measureAmbient(slitFunction: SlitFunction? = nil, observer: NativeObserver = .standard) throws -> NativeAmbientReading {
        if let slitFunction {
            try validateSlitFunction(slitFunction, mode: .ambient)
            let spectra = try captureSpectra(includeFine: true, ambient: true)
            return try NativeAmbientReading(spectrum: spectra.fine, slitFunction: slitFunction, observer: observer)
        }
        let spectra = try captureSpectra(includeFine: false, ambient: true)
        return try NativeAmbientReading(spectrum: spectra.standard, observer: observer)
    }

    /// Both reconstructions use the same exposure, dark correction, and raw detector samples.
    public func measureSpectralPair() throws -> (standard: NativeMeterReading, fine: NativeMeterReading) {
        let spectra = try captureSpectra(includeFine: true)
        return (try CIE1931.reading(spectrum: spectra.standard).recorded(with: spectra.acquisition),
                try CIE1931.reading(spectrum: spectra.fine, grid: .fine).recorded(with: spectra.acquisition))
    }

    public func reflectiveAperture() throws -> ReflectiveAperture {
        guard let usb else { throw invalid("Connect the i1Pro 3 Plus first.") }
        return ReflectiveAperture(sensor: try adapter(usb))
    }

    @discardableResult
    public func calibrateReflection(condition: ReflectiveCondition = .m2,
                                     diagnosticsDirectory: URL? = nil) throws -> CalibrationReport {
        calibration = nil
        reflectiveWhite = nil
        defer { if reflectiveWhite == nil { calibration = nil } }
        guard let usb, let factory else { throw invalid("Connect the i1Pro 3 Plus first.") }
        try checkAperture(usb, condition: condition, onTile: true)
        let report = try calibrateWavelengthAndDark(tileSensor: condition.usesPolarizer ? 6 : 5,
                                                    diagnosticsDirectory: diagnosticsDirectory)
        try factory.reflectanceModel.validate()
        guard let calibration else { throw ReflectiveCalibrationRequired() }
        var multiplier = 1
        var white = try captureReflection(usb, factory: factory, calibration: calibration, condition: condition,
                                          onTile: true, multiplier: multiplier)
        if condition.usesPolarizer, white.peak > 0 {
            let ratio = 0.60 * factory.saturation / white.peak
            multiplier = ratio >= 2 ? max(2, Int(min(8, ratio) / 2) * 2) : 1
            if multiplier > 1 {
                white = try captureReflection(usb, factory: factory, calibration: calibration, condition: condition,
                                              onTile: true, multiplier: multiplier)
            }
        }
        let minimum = (white.ultraviolet.spectrum.max() ?? 0) * 0.001
        guard minimum > 0, white.ultraviolet.spectrum.allSatisfy({ $0.isFinite && $0 > minimum }) else {
            throw TileCalibrationError.reference("The white tile gave too little signal. Check that it is clean and reseat the meter.")
        }
        if let visible = white.visible {
            guard visible.spectrum.indices.allSatisfy({ factory.reflectanceModel.visibleWhite[$0] <= 1 || visible.spectrum[$0] > minimum }) else {
                throw TileCalibrationError.reference("The visible exposure on the white tile was too weak. Reseat the meter and try again.")
            }
        }
        reflectiveWhite = ReflectiveWhiteCalibration(polarized: condition.usesPolarizer, multiplier: multiplier, capture: white)
        return report
    }

    public func measureReflection(condition: ReflectiveCondition = .m2,
                                  slitFunction: SlitFunction? = nil, observer: NativeObserver = .standard) throws -> ReflectiveSwatchReading {
        guard let usb, let factory, let calibration, let reflectiveWhite,
              reflectiveWhite.polarized == condition.usesPolarizer,
              calibration.created.duration(to: .now) < Self.calibrationLifetime else {
            throw ReflectiveCalibrationRequired()
        }
        if let slitFunction { try validateSlitFunction(slitFunction, mode: .init(condition: condition)) }
        let swatch = try captureReflection(usb, factory: factory, calibration: calibration, condition: condition,
                                           onTile: false, multiplier: reflectiveWhite.multiplier)
        let white = reflectiveWhite.capture
        let spectrum: [Double]
        if let visible = swatch.visible, let whiteVisible = white.visible {
            let model = factory.reflectanceModel
            let visibleSignal = try visible.corrected(to: whiteVisible, bands: model.visibleWhite)
            let uvSignal = try swatch.ultraviolet.corrected(to: white.ultraviolet, bands: model.ultravioletWhite)
            let unpolarized = model.visibleWhite.indices.map { band in
                let reference = model.visibleWhite[band]
                return reference <= 1 ? 0 : visibleSignal[band] * reference / whiteVisible.spectrum[band]
            }
            let ultraviolet = model.ultravioletWhite.indices.map { band in
                uvSignal[band] * model.ultravioletWhite[band] / white.ultraviolet.spectrum[band]
            }
            spectrum = try model.spectrum(visible: unpolarized, ultraviolet: ultraviolet,
                                          tile: factory.tileReflectance, condition: condition)
        } else {
            let signal = try swatch.ultraviolet.corrected(to: white.ultraviolet, bands: white.ultraviolet.spectrum)
            spectrum = try ReflectiveSwatchReading.normalize(swatch: signal, white: white.ultraviolet.spectrum,
                                                             tile: factory.tileReflectance)
        }
        let reflectance = try slitFunction?.corrected(spectrum) ?? spectrum
        return try ReflectiveSwatchReading(spectrum: reflectance, condition: condition,
                                          slitFunctionID: slitFunction?.identifier, observer: observer)
    }

    private func checkAperture(_ usb: MonitorUSB, condition: ReflectiveCondition, onTile: Bool) throws {
        let aperture = ReflectiveAperture(sensor: try adapter(usb))
        guard aperture.accepts(condition, onTile: onTile) else {
            let target = onTile ? "matching white calibration tile" : "printed swatch"
            throw invalid("Fit the \(condition.apertureName) and place the meter on the \(target) for \(condition.rawValue).")
        }
    }

    private func captureReflection(_ usb: MonitorUSB, factory: I1Pro3Factory, calibration: DarkCalibration,
                                   condition: ReflectiveCondition, onTile: Bool, multiplier: Int) throws -> I1Pro3ReflectiveCapture {
        try checkAperture(usb, condition: condition, onTile: onTile)
        let delta = try temperature(usb) - calibration.temperature
        guard abs(delta) <= 4 else { throw ReflectiveCalibrationRequired() }
        let currents = try factory.reflectiveLEDCurrents(polarized: condition.usesPolarizer)
        let placement = onTile ? "Keep the meter on its matching white calibration tile."
            : "Hold the meter flat on one colour of the printed swatch."

        try usb.writeControl(0x3a, payload: Data([UInt8(multiplier)]))
        try checkMeasurementStatus(usb)
        try usb.writeControl(0x2d, payload: Data(currents))
        let darkBefore = try reflectiveBurst(usb, frames: 10, multiplier: multiplier, flags: 0)
        let lit = try reflectiveBurst(usb, frames: 22, multiplier: multiplier, flags: condition.usesPolarizer ? 4 : 3)
        let darkAfter = try reflectiveBurst(usb, frames: 10, multiplier: multiplier, flags: 0)
        try checkAperture(usb, condition: condition, onTile: onTile)
        try Task.checkCancellation()

        let exposure = Double(multiplier) * seconds(minimumTicks)
        func darkCorrected(_ path: KeyPath<ReflectivePacket, [Double]>) throws -> [[Double]] {
            let before = try factory.darkLimits.average(darkBefore.map { $0[keyPath: path] },
                                                        exposure: exposure, placement: placement)
            let after = try factory.darkLimits.average(darkAfter.map { $0[keyPath: path] },
                                                       exposure: exposure, placement: placement)
            let dark = zip(before, after).map { ($0 + $1) / 2 }
            let spectra = try lit.map { packet in
                let values = packet[keyPath: path].dropFirst()
                let pixels = zip(values, dark.dropFirst()).map(-)
                guard !values.contains(65_535), pixels.allSatisfy({ $0 < factory.saturation }) else {
                    throw invalid("The reflective reading saturated. \(placement)")
                }
                return pixels
            }
            guard Self.reflectiveFramesAreStable(spectra) else {
                throw invalid("The reading changed during capture. \(placement)")
            }
            return spectra
        }

        let telemetry = try Self.meanLampTelemetry(lit)
        let visibleLamp = factory.visibleLamp.spectrum(telemetry: telemetry)
        let uvLamp = factory.uvLamp.spectrum(telemetry: telemetry)
        func signal(_ frames: [[Double]], lamp: [Double]) throws -> I1Pro3ReflectiveSignal {
            let counts = (0..<128).map { cell in
                frames.reduce(0.0) { $0 + factory.linearize($1[cell]) } / Double(frames.count)
            }
            let spectrum = try factory.reflectiveSignal(counts: counts, shift: calibration.shift, deltaTemperature: delta)
            return I1Pro3ReflectiveSignal(spectrum: spectrum, lamp: lamp)
        }
        let uvFrames = try darkCorrected(\.ultraviolet)
        let peak = uvFrames.lazy.compactMap { $0.max() }.max() ?? 0
        if condition.usesPolarizer {
            let model = factory.reflectanceModel
            let mixedLamp = visibleLamp.indices.map { band in
                let visible = model.visibleWhite[band], uv = model.ultravioletWhite[band]
                return (visibleLamp[band] * visible + uvLamp[band] * uv) / (visible + uv)
            }
            return try I1Pro3ReflectiveCapture(visible: nil, ultraviolet: signal(uvFrames, lamp: mixedLamp), peak: peak)
        }
        let visibleFrames = try darkCorrected(\.visible)
        return try I1Pro3ReflectiveCapture(visible: signal(visibleFrames, lamp: visibleLamp),
                                          ultraviolet: signal(uvFrames, lamp: uvLamp), peak: peak)
    }

    static func reflectiveFramesAreStable(_ frames: [[Double]]) -> Bool {
        guard let first = frames.first, !first.isEmpty,
              frames.allSatisfy({ $0.count == first.count }) else { return false }

        let pixelCount = Double(first.count)
        let reference = first.indices.map { pixel in
            frames.reduce(0.0) { $0 + $1[pixel] } / Double(frames.count)
        }
        let referenceLevel = reference.reduce(0, +) / pixelCount
        let referenceRMS = sqrt(reference.reduce(0.0) { $0 + $1 * $1 } / pixelCount)
        let levelLimit = max(40, 0.08 * referenceLevel)
        // The absolute floor is in detector counts, so a dark swatch's read noise does not look like motion.
        let spectralLimit = max(40, 0.08 * referenceRMS)

        return frames.allSatisfy { frame in
            let level = frame.reduce(0, +) / pixelCount
            let squaredDifference = zip(frame, reference).reduce(0.0) { sum, pair in
                let difference = pair.0 - pair.1
                return sum + difference * difference
            }
            return abs(level - referenceLevel) <= levelLimit
                && sqrt(squaredDifference / pixelCount) <= spectralLimit
        }
    }

    private func reflectiveBurst(_ usb: MonitorUSB, frames: Int, multiplier: Int,
                                 flags: UInt32) throws -> [ReflectivePacket] {
        try Task.checkCancellation()
        let stride = max(1, multiplier / 2)
        let warmup = flags == 0 ? 0 : ((77 + stride - 1) / stride) * stride
        let packets = warmup + frames * stride
        let words = [UInt32(packets), flags].map(\.littleEndian)
        let payload = words.withUnsafeBytes { Data($0) }
        let bytes = try usb.exchange(0x22, payload: payload, length: UInt(packets * 564),
                                     timeout: 2 + Double(packets) * 2 * seconds(minimumTicks))
        try checkMeasurementStatus(usb)
        let decoded = try Self.decodeReflectiveBurst(bytes, count: packets)
        return (0..<frames).map { decoded[warmup + ($0 + 1) * stride - 1] }
    }

    struct ReflectivePacket {
        let visible: [Double]
        let ultraviolet: [Double]
        let lampTelemetry: [Double]
    }

    static func decodeReflectiveBurst(_ data: Data, count: Int) throws -> [ReflectivePacket] {
        let bytes = [UInt8](data)
        guard count > 0, bytes.count / 564 == count, bytes.count % 564 == 0 else {
            throw invalid("The spectrometer returned an incomplete reflective burst.")
        }
        return try stride(from: 0, to: bytes.count, by: 564).map { start in
            let voltage = (Double(bytes.little16(start)) / 13_107 + 6.5) / 2.988
            let thermistor = Double(bytes.little16(start + 4))
            let temperature = 3490 / (11.70551735703505 - log(65_535 / thermistor - 1)) - 273.15
            let monitors = (0..<6).map { Double(bytes.little16(start + 552 + 2 * $0)) }
            return try ReflectivePacket(visible: decodeSensorFrame(bytes, offset: start + 12),
                                    ultraviolet: decodeSensorFrame(bytes, offset: start + 284),
                                    lampTelemetry: [voltage, temperature] + monitors)
        }
    }

    private static func meanLampTelemetry(_ packets: [ReflectivePacket]) throws -> [Double] {
        let valid = packets.filter { (-20...100).contains($0.lampTelemetry[1]) }
        guard !valid.isEmpty else { throw invalid("The illumination sensor did not report a valid temperature.") }
        return (0..<8).map { channel in
            valid.reduce(0.0) { $0 + $1.lampTelemetry[channel] } / Double(valid.count)
        }
    }

    private func captureSpectra(includeFine: Bool, ambient: Bool = false,
                                displayExposure: NativeDisplayExposure = .standard) throws
        -> (standard: [Double], fine: [Double], acquisition: DisplayAcquisition) {
        guard let usb, let factory, let calibration else { throw invalid("Calibrate the meter on its tile first.") }
        guard calibration.created.duration(to: .now) < Self.calibrationLifetime else {
            throw invalid("The spectrometer calibration expired. Recalibrate on its tile.")
        }
        let expectedAdapter: UInt8 = ambient ? 5 : 1
        let placement = ambient ? "Fit the matching ambient-light diffuser before measuring."
            : "Remove the calibration tile or ambient adapter and place the meter against the screen."
        guard try adapter(usb) == expectedAdapter else { throw invalid(placement) }
        let ambientGain = try ambient ? factory.ambientGains() : nil
        let boardTemperature = try temperature(usb)
        guard abs(boardTemperature - calibration.temperature) <= 4 else {
            throw invalid("The meter temperature changed. Recalibrate on its tile.")
        }
        let previewCount = min(80, max(8, Int(0.12 / seconds(minimumTicks))))
        let previewFrames = try capture(usb, ticks: minimumTicks, count: previewCount)
        guard !previewFrames.contains(where: { $0.dropFirst().contains(65_535) }) else {
            throw invalid("The spectrometer saturated at its shortest exposure.")
        }
        let preview = average(previewFrames)
        let previewDark = calibration.dark(shield: preview[0], seconds: seconds(minimumTicks))
        let maximum = zip(preview.dropFirst(), previewDark).map(-).max() ?? 0
        guard maximum < factory.saturation else { throw invalid("The spectrometer saturated at its shortest exposure.") }
        let desired = seconds(minimumTicks) * (0.64 * factory.saturation / max(1, maximum))
        var exposureTicks = ticks(for: min(2, desired))
        for retry in 0..<3 {
            let exposure = seconds(exposureTicks)
            let budget = ambient ? 2.0 : displayExposure.integrationBudget(for: exposure)
            let sampleCount = min(200, max(2, Int(ceil(budget / exposure))))
            let frames = try capture(usb, ticks: exposureTicks, count: sampleCount)
            let shield = frames.reduce(0.0) { $0 + $1[0] } / Double(frames.count)
            let dark = calibration.dark(shield: shield, seconds: exposure)
            let saturated = frames.contains { frame in
                let pixels = frame.dropFirst()
                return pixels.contains(65_535) || zip(pixels, dark).contains { $0 - $1 >= factory.saturation }
            }
            if saturated {
                guard exposureTicks > minimumTicks else { break }
                exposureTicks = max(minimumTicks, exposureTicks / 2)
                continue
            }
            var counts = Array(repeating: 0.0, count: 128)
            for frame in frames {
                for cell in counts.indices {
                    counts[cell] += factory.linearize(frame[cell + 1] - dark[cell])
                }
            }
            let normalized = counts.map { $0 / (Double(frames.count) * exposure) }
            let deltaTemperature = boardTemperature - calibration.temperature
            let spectra = factory.spectra(counts: normalized, shift: calibration.shift, deltaTemperature: deltaTemperature,
                                          includeFine: includeFine, ambientGain: ambientGain)
            guard try adapter(usb) == expectedAdapter else { throw invalid(placement) }
            try Task.checkCancellation()
            let acquisition = DisplayAcquisition.spectrometer(
                calibrationID: calibration.id, shift: calibration.shift, tileTemperature: calibration.temperature,
                boardTemperature: boardTemperature, previewPeak: maximum, ticks: exposureTicks,
                seconds: exposure, frames: frames.count, retries: retry, shield: shield)
            return (spectra.standard, spectra.fine, acquisition)
        }
        throw invalid(ambient ? "The ambient light saturated the meter." : "The spectrometer saturated. Lower the displayed patch brightness and retry.")
    }

    public func close() {
        calibration = nil
        reflectiveWhite = nil
        factory = nil
        usb = nil
    }

    private func capture(_ usb: MonitorUSB, ticks: UInt32, count: Int, flags: UInt32 = 0,
                         record: (Data) -> Void = { _ in }) throws -> [[Double]] {
        try Task.checkCancellation()
        let words = [UInt32(count), ticks, flags].map(\.littleEndian)
        let payload = words.withUnsafeBytes { Data($0) }
        let packet = try usb.exchange(0x27, payload: payload, length: UInt(count * 268),
                                      timeout: 2 + Double(count) * seconds(ticks))
        record(packet)
        let bytes = [UInt8](packet)
        guard bytes.count == count * 268 else { throw invalid("The spectrometer returned an incomplete sample burst.") }
        try checkMeasurementStatus(usb)
        return try stride(from: 0, to: bytes.count, by: 268).map { try Self.decodeSensorFrame(bytes, offset: $0) }
    }

    private func checkMeasurementStatus(_ usb: MonitorUSB) throws {
        let status = [UInt8](try usb.readControl(0x2b, length: 4))
        guard status.count == 4, status.little32(0) == 0 else { throw invalid("The spectrometer reported a measurement error.") }
        try Task.checkCancellation()
    }

    static func decodeSensorFrame(_ bytes: [UInt8], offset: Int) throws -> [Double] {
        guard offset >= 0, offset <= bytes.count - 268 else { throw invalid("Incomplete detector frame.") }
        // Word 5 is unused. Clipping in any of the five shield channels would
        // bias the dark correction for all 128 pixels if averaged first.
        var shield = 0.0
        for channel in 0..<5 {
            let value = bytes.little16(offset + 2 * channel)
            guard value < 65_535 else { throw invalid("The detector shield clipped. Retry the capture.") }
            shield += Double(value)
        }
        shield /= 5
        let pixels = (0..<128).map { Double(bytes.little16(offset + 12 + 2 * $0)) }
        return [shield] + pixels
    }

    private func average(_ frames: [[Double]]) -> [Double] {
        (0..<129).map { index in frames.reduce(0.0) { $0 + $1[index] } / Double(frames.count) }
    }

    private func adapter(_ usb: MonitorUSB) throws -> UInt8 {
        guard let value = try usb.readControl(0x38, length: 1).first else { throw invalid("The meter head sensor did not respond.") }
        return value
    }

    private func temperature(_ usb: MonitorUSB) throws -> Double {
        let bytes = [UInt8](try usb.readControl(0x2c, length: 4))
        guard bytes.count == 4 else { throw invalid("The meter temperature did not respond.") }
        let celsius = Double(Float(bitPattern: bytes.little32(0)))
        guard (-10...70).contains(celsius) else { throw invalid("The meter reported an invalid temperature.") }
        return celsius
    }

    private func seconds(_ ticks: UInt32) -> Double { Double(ticks) * clock }
    private func ticks(for seconds: Double) -> UInt32 { max(minimumTicks, UInt32((seconds / clock).rounded())) }
}

private struct DarkCalibration {
    let id: UUID
    let offsets: [Double]
    let slopes: [Double]
    let shift: Double
    let temperature: Double
    let created: ContinuousClock.Instant

    func dark(shield: Double, seconds: Double) -> [Double] {
        let scaled = (shield - seconds * slopes[0]) / offsets[0]
        return (1..<129).map { offsets[$0] * scaled + slopes[$0] * seconds }
    }
}

private func invalid(_ message: String) -> ArgumentError { .invalid(message) }

private extension [UInt8] {
    func little16(_ offset: Int) -> UInt32 { UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 }
    func little32(_ offset: Int) -> UInt32 { little16(offset) | little16(offset + 2) << 16 }
    func big16(_ offset: Int) -> UInt32 { UInt32(self[offset]) << 8 | UInt32(self[offset + 1]) }
    func big32(_ offset: Int) -> UInt32 { big16(offset) << 16 | big16(offset + 2) }
}

struct I1Pro3DarkLimits {
    let fixed: Double
    let variable: Double
    let saturation: Double

    func average(_ frames: [[Double]], exposure: Double, placement: String) throws -> [Double] {
        guard !frames.isEmpty, exposure.isFinite, exposure > 0 else { throw invalid("Invalid dark capture.") }
        let allowance = fixed + exposure * variable
        var sums = [Double](repeating: 0, count: 129)
        for frame in frames {
            guard frame.count == sums.count, (0..<65_535).contains(frame[0]) else {
                throw invalid("Invalid dark detector frame.")
            }
            let shield = frame[0]
            var total = 0.0
            for i in 1..<frame.count {
                let pixel = frame[i]
                guard (0..<65_535).contains(pixel), pixel - shield < saturation else {
                    throw invalid("A dark sample saturated. " + placement)
                }
                total += pixel
                sums[i] += pixel
            }
            // Compare each exposure to its own shield before combining frames.
            guard total / 128 < shield + allowance else {
                throw invalid("Too much light reached the sensor during dark capture. " + placement)
            }
            sums[0] += shield
        }
        return sums.map { $0 / Double(frames.count) }
    }
}

struct I1Pro3Factory {
    let chipID: Data
    let serial: UInt32
    let saturation: Double
    let darkLimits: I1Pro3DarkLimits
    let referenceExposure: Double
    private let maximumWavelengthError: Double
    private let referenceWidth: Double
    private let widthTolerance: Double
    private let thermalSlope: Double
    private let wavelengths: [Double]
    private let reflectiveWavelengths: [Double]
    let tileReflectance: [Double]
    private let ledCurrents: [UInt32]
    private let polarizerCurrents: [UInt32]
    let reflectanceModel: I1Pro3ReflectanceModel
    let visibleLamp: I1Pro3LampModel
    let uvLamp: I1Pro3LampModel
    private let referenceSpectrum: [Double]
    private let gains: [Double]
    private let ambientFactors: [Double]
    private let linearity: [Double]
    private let strayLight: [Double]

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count == 16_384, bytes.big32(4) == 1,
              Self.checksum(bytes[4..<24]) == bytes.big32(0) else {
            throw TileCalibrationError.configuration("The meter reported unsupported or damaged calibration memory.")
        }
        let base = Int(bytes.big16(0x10))
        let end = base + 0x2c50
        guard base >= 24, end <= bytes.count,
              Self.checksum(bytes[base + 4..<base + 0x298] + bytes[base + 0x2b0..<end]) == bytes.big32(base),
              bytes.big32(base + 0x2b0) == 0x20, bytes.big32(base + 0x2c0) & 0x30 == 0x30 else {
            throw TileCalibrationError.configuration("This driver requires a revision-1 i1Pro3 Plus with intact factory calibration.")
        }
        func number(_ offset: Int) -> Double { Double(Float(bitPattern: bytes.big32(base + offset))) }
        self.chipID = Data(bytes[base + 0x2b8..<base + 0x2c0])
        self.serial = bytes.big32(base + 0x28c)
        self.saturation = Double(bytes.big32(base + 0x288))
        self.darkLimits = I1Pro3DarkLimits(fixed: number(0x2cc), variable: number(0x2c8), saturation: saturation)
        self.referenceExposure = number(0x284)
        self.maximumWavelengthError = number(0x4f0)
        self.referenceWidth = number(0x4f4)
        self.widthTolerance = number(0x4f8)
        self.thermalSlope = number(0x2c4c)
        self.wavelengths = (0..<128).map { number(0x1124 + 4 * $0) }
        self.reflectiveWavelengths = (0..<128).map { number(0xf24 + 4 * $0) }
        self.tileReflectance = (0..<36).map { number(0x1c + 4 * $0) }
        self.ledCurrents = [0x1328, 0x132a, 0x132c, 0x132e, 0x1330].map { bytes.big16(base + $0) }
        self.polarizerCurrents = [0x1328, 0x132a, 0x2c48, 0x2c4a, 0x1330].map { bytes.big16(base + $0) }
        func spectrum(_ offset: Int) -> [Double] { (0..<36).map { number(offset + 4 * $0) } }
        func window(_ offset: Int) -> [Double] {
            (0..<18).map { number(offset + 4 * $0) } + Array(repeating: 0, count: 18)
        }
        self.reflectanceModel = I1Pro3ReflectanceModel(
            visibleWhite: spectrum(0x2b28), ultravioletWhite: spectrum(0x2bb8), radianceGain: spectrum(0x13c),
            reflectedUV: window(0x2a98), fluorescenceShape: window(0x2ae0), legacyWeight: window(0x29b4),
            daylightWeight: window(0x29fc), cutoffWeight: window(0x2a44)
        )
        self.visibleLamp = I1Pro3LampModel(visible: true, float: number, byte: { bytes[base + $0] })
        self.uvLamp = I1Pro3LampModel(visible: false, float: number, byte: { bytes[base + $0] })
        self.referenceSpectrum = (0..<128).map { Double(bytes.big16(base + 0x2f0 + 2 * $0)) }
        self.gains = (0..<36).map { number(0x13c + 4 * $0) }
        self.ambientFactors = spectrum(0x1cc)
        self.linearity = (0..<4).map { number(0x0c + 4 * $0) }
        let scale = number(0xf20)
        self.strayLight = (0..<(36 * 36)).map { index in
            let encoded = Int16(bitPattern: UInt16(bytes.big16(base + 0x500 + 2 * index)))
            return Double(encoded) * scale / 32_767
        }
        guard (1_000...65_535).contains(saturation), (0.01...0.5).contains(referenceExposure),
              (0.1...10).contains(maximumWavelengthError), abs(thermalSlope) < 1,
              darkLimits.fixed.isFinite, darkLimits.variable.isFinite, scale.isFinite,
              referenceWidth.isFinite, referenceWidth > 0, widthTolerance.isFinite, widthTolerance >= 0,
              reflectiveWavelengths.allSatisfy(\.isFinite),
              zip(reflectiveWavelengths, reflectiveWavelengths.dropFirst()).allSatisfy({ $0 < $1 }),
              wavelengths.allSatisfy(\.isFinite), wavelengths.first! < 373, wavelengths.last! > 737,
              zip(wavelengths, wavelengths.dropFirst()).allSatisfy({ $0 < $1 }),
              gains.allSatisfy({ $0.isFinite && $0 > 0 }), linearity.allSatisfy(\.isFinite) else {
            throw TileCalibrationError.configuration("The factory calibration contains invalid optical coefficients.")
        }
        _ = try Self.referencePeak(referenceSpectrum, maximumWavelengthError: maximumWavelengthError)
    }

    private static func checksum(_ values: some Sequence<UInt8>) -> UInt32 {
        var crc = UInt32.max
        for value in values {
            crc ^= UInt32(value)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0x82f63b78 : 0) }
        }
        return ~crc
    }

    func linearize(_ count: Double) -> Double {
        linearity.reversed().reduce(0) { $0 * count + $1 }
    }

    func reflectiveLEDCurrents(polarized: Bool) throws -> [UInt8] {
        let currents = polarized ? polarizerCurrents : ledCurrents
        guard currents[0] > 0, currents.allSatisfy({ $0 <= UInt8.max }),
              tileReflectance.allSatisfy({ (0.2...1.1).contains($0) }) else {
            throw TileCalibrationError.configuration("The meter’s factory reflective calibration data is invalid.")
        }
        return currents.map(UInt8.init)
    }

    func reflectiveSignal(counts: [Double], shift: Double, deltaTemperature: Double) throws -> [Double] {
        guard reflectiveWavelengths.first! < 380, reflectiveWavelengths.last! > 730,
              zip(reflectiveWavelengths, reflectiveWavelengths.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw TileCalibrationError.configuration("The meter’s factory reflective wavelength table is invalid.")
        }
        let calibrated = reflectiveWavelengths.indices.map {
            Self.interpolate(reflectiveWavelengths, index: Double($0) + shift) + thermalSlope * deltaTemperature
        }
        // White and sample use the same detector response. Their ratio needs no emissive radiance gain.
        return Self.reconstructSpectra(detector: Array(counts.reversed()), wavelengths: calibrated,
                                       gains: Array(repeating: 1, count: 36), strayLight: strayLight,
                                       includeFine: false).standard
    }

    @discardableResult
    static func validateReferenceWidth(_ measured: [Double], wavelengths: [Double],
                                       nominal: Double, tolerance: Double) throws -> Double {
        // Calculate the full width at half maximum in nm. The factory width
        // is defined on the reflective wavelength scale, including in display mode.
        guard measured.count == 128, wavelengths.count == 128, wavelengths.allSatisfy(\.isFinite),
              zip(wavelengths, wavelengths.dropFirst()).allSatisfy({ $0 < $1 }),
              let measuredMax = measured.max(), measuredMax > 0 else {
            throw invalid("Invalid wavelength reference or factory wavelength table.")
        }
        let half = measuredMax * 0.5
        guard measured.allSatisfy(\.isFinite),
              nominal.isFinite, nominal > 0,
              tolerance.isFinite, tolerance >= 0,
              let peakIndex = measured.firstIndex(of: measuredMax),
              let left = measured[..<peakIndex].lastIndex(where: { $0 <= half }),
              let right = measured[peakIndex...].firstIndex(where: { $0 <= half }) else {
            throw TileCalibrationError.reference("The wavelength reference has no valid half-height crossings.")
        }
        func crossing(_ outside: Int, _ inside: Int) -> Double {
            let fraction = (half - measured[outside]) / (measured[inside] - measured[outside])
            let bin = Double(outside) + fraction * Double(inside - outside)
            return Self.interpolate(wavelengths, index: 127 - bin)
        }
        let width = crossing(left, left + 1) - crossing(right, right - 1)
        guard width > 0, abs(width - nominal) <= tolerance else {
            throw TileCalibrationError.reference("The wavelength reference width is outside the factory tolerance. Reseat the meter and retry.")
        }
        return width
    }

    func tileTrace(sensor: UInt8, clock: Double) -> TileCalibrationTrace {
        TileCalibrationTrace(serial: serial, sensor: sensor, secondsPerTick: clock, reference: referenceSpectrum,
                             linearity: linearity, reflectiveWavelengths: reflectiveWavelengths,
                             emissiveWavelengths: wavelengths, nominalWidth: referenceWidth,
                             widthTolerance: widthTolerance, maximumWavelengthError: maximumWavelengthError)
    }

    func wavelengthFit(measured raw: [Double]) throws -> WavelengthFit {
        guard raw.count == 128, raw.allSatisfy(\.isFinite), let rawMax = raw.max(),
              rawMax > 500, rawMax < saturation else {
            throw TileCalibrationError.reference("The wavelength-reference signal was too weak or saturated.")
        }
        let measured = raw.map(linearize)
        let measuredMax = measured.max() ?? 0
        guard measuredMax > 500, measuredMax < saturation else {
            throw TileCalibrationError.reference("The wavelength-reference signal was too weak or saturated.")
        }
        let width = try Self.validateReferenceWidth(measured, wavelengths: reflectiveWavelengths,
                                                    nominal: referenceWidth, tolerance: widthTolerance)
        return try Self.fitReference(measured, referenceSpectrum: referenceSpectrum, width: width,
                                     wavelengths: wavelengths, maximumWavelengthError: maximumWavelengthError)
    }

    // Only factory data determines the reference peak and the search margins.
    // Reject a damaged table at connection, before asking the operator to use the tile.
    private static func referencePeak(_ spectrum: [Double], maximumWavelengthError: Double) throws
        -> (maximum: Double, bins: [Int], maxShift: Double) {
        guard spectrum.count == 128, spectrum.allSatisfy(\.isFinite),
              let maximum = spectrum.max(), maximum > 500, (0.1...10).contains(maximumWavelengthError) else {
            throw TileCalibrationError.configuration("The meter’s stored factory wavelength reference is missing or invalid.")
        }
        let bins = spectrum.indices.filter { spectrum[$0] > maximum * 0.15 }
        let maxShift = min(maximumWavelengthError, 8) / 2.5
        guard let first = bins.first, let last = bins.last, bins.count >= 3,
              Double(first) >= maxShift, Double(last) + maxShift <= 127 else {
            throw TileCalibrationError.configuration("The meter’s stored factory wavelength reference peak is incomplete.")
        }
        return (maximum, bins, maxShift)
    }

    static func fitReference(_ measured: [Double], referenceSpectrum: [Double], width: Double,
                             wavelengths: [Double], maximumWavelengthError: Double) throws -> WavelengthFit {
        guard measured.count == 128, measured.allSatisfy(\.isFinite), let measuredMax = measured.max(), measuredMax > 0,
              wavelengths.count == 128, width.isFinite, width > 0 else {
            throw invalid("Invalid wavelength reference data.")
        }
        let (referenceMax, peakBins, maxShift) = try referencePeak(referenceSpectrum, maximumWavelengthError: maximumWavelengthError)
        let measuredShape = measured.map { $0 / measuredMax }
        let candidates = stride(from: -maxShift, through: maxShift, by: 0.02).map { shift in
            let error = peakBins.reduce(0.0) {
                let expected = referenceSpectrum[$1] / referenceMax
                let observed = Self.interpolate(measuredShape, index: Double($1) + shift)
                return $0 + pow(expected - observed, 2)
            }
            return (shift, error / Double(peakBins.count))
        }
        guard let best = candidates.min(by: { $0.1 < $1.1 }),
              abs(best.0) < maxShift - 0.03, best.1.isFinite,
              let peak = referenceSpectrum.firstIndex(of: referenceMax) else {
            throw TileCalibrationError.reference("The wavelength reference disagrees with factory calibration. Reseat the meter and retry.")
        }
        let cell = Double(127 - peak)
        guard abs(Self.interpolate(wavelengths, index: cell - best.0) - wavelengths[Int(cell)]) <= maximumWavelengthError else {
            throw TileCalibrationError.reference("The wavelength reference drift exceeds the factory limit.")
        }
        return WavelengthFit(shift: best.0, normalizedRMS: sqrt(best.1), peak: measuredMax, widthNM: width)
    }

    func ambientGains() throws -> [Double] {
        try Self.ambientGains(radianceGains: gains, factors: ambientFactors)
    }

    static func ambientGains(radianceGains: [Double], factors: [Double]) throws -> [Double] {
        guard radianceGains.count == NativeSpectralGrid.standard.sampleCount, factors.count == radianceGains.count else {
            throw TileCalibrationError.configuration("The meter’s factory ambient calibration is incomplete.")
        }
        let corrected = zip(radianceGains, factors).map(*)
        guard factors.allSatisfy({ $0.isFinite && $0 > 0 }), corrected.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw TileCalibrationError.configuration("The meter’s factory ambient calibration is invalid.")
        }
        return corrected
    }

    func spectra(counts: [Double], shift: Double, deltaTemperature: Double,
                 includeFine: Bool, ambientGain: [Double]? = nil) -> (standard: [Double], fine: [Double]) {
        let calibrated = wavelengths.indices.map {
            Self.interpolate(wavelengths, index: Double($0) + shift) + thermalSlope * deltaTemperature
        }
        return Self.reconstructSpectra(detector: Array(counts.reversed()), wavelengths: calibrated,
                                       gains: ambientGain ?? gains, strayLight: strayLight, includeFine: includeFine)
    }

    static func reconstructSpectra(detector: [Double], wavelengths: [Double], gains: [Double],
                                   strayLight: [Double], includeFine: Bool) -> (standard: [Double], fine: [Double]) {
        func bands(on grid: NativeSpectralGrid) -> [Double] {
            let width = grid.spacingNanometers
            return (0..<grid.sampleCount).map { band in
                let center = grid.startNanometers + Double(band) * width
                // Between detector knots the local interpolant is cubic. Split at each
                // knot and at the filter apex so the integrand is at most quartic.
                let left = center - width
                let right = center + width
                var cuts = wavelengths.filter { left < $0 && $0 < right }
                cuts.append(center)
                cuts.sort()
                cuts.append(right)

                var lower = left
                var area = 0.0
                for upper in cuts where upper > lower {
                    let half = (upper - lower) / 2
                    let mid = lower + half
                    let offset = half * sqrt(3.0 / 5.0)
                    func weightedSignal(_ wavelength: Double) -> Double {
                        let value = interpolateSpectrum(at: wavelength, wavelengths: wavelengths, values: detector)
                        return value * (1 - abs(wavelength - center) / width)
                    }
                    // Three-point Gauss–Legendre is exact through degree five.
                    area += half / 9 * (5 * weightedSignal(mid - offset) + 8 * weightedSignal(mid)
                                        + 5 * weightedSignal(mid + offset))
                    lower = upper
                }
                return area / width
            }
        }

        let rawStandard = bands(on: .standard)
        let count = rawStandard.count
        let leakage = (0..<count).map { band in
            (0..<count).reduce(0.0) { $0 + rawStandard[$1] * strayLight[band * count + $1] }
        }
        let standard = rawStandard.indices.map { (rawStandard[$0] + leakage[$0]) * gains[$0] }
        guard includeFine else { return (standard, []) }

        let rawFine = bands(on: .fine)
        // The factory provides gain and stray-light data on the 10 nm grid. Evaluate the
        // factory stray-light model there, then interpolate its correction and the factory gains.
        // The fine-grid signal itself comes from the wavelength-calibrated detector samples.
        let fine = rawFine.indices.map { index in
            let coarseIndex = Double(index) / 3
            return (rawFine[index] + interpolate(leakage, index: coarseIndex)) * interpolate(gains, index: coarseIndex)
        }
        return (standard, fine)
    }

    private static func interpolate(_ samples: [Double], index: Double) -> Double {
        let lo = max(0, min(samples.count - 2, Int(floor(index))))
        return samples[lo] + (index - Double(lo)) * (samples[lo + 1] - samples[lo])
    }

    private static func interpolateSpectrum(at wavelength: Double, wavelengths: [Double], values: [Double]) -> Double {
        let upper = wavelengths.firstIndex(where: { $0 > wavelength }) ?? (wavelengths.count - 1)
        let start = max(0, min(wavelengths.count - 4, upper - 2))
        let window = start..<(start + 4)
        return window.reduce(0) { total, sample in
            let weight = window.filter { $0 != sample }.reduce(1.0) {
                $0 * (wavelength - wavelengths[$1]) / (wavelengths[sample] - wavelengths[$1])
            }
            return total + values[sample] * weight
        }
    }
}

enum CIE1931 {
    // CIE DS xvudnb9b, CC BY-SA 4.0. The resource is the unmodified 1 nm table.
    static let curves: Result<[[Double]], Error> = Result {
        guard let url = Bundle.module.url(forResource: "CIE_xyz_1931_2deg", withExtension: "csv") else {
            throw invalid("The CIE standard observer dataset is missing.")
        }
        return try parseObserverTable(String(contentsOf: url, encoding: .utf8))
    }

    static func parseObserverTable(_ csv: String) throws -> [[Double]] {
        // The bundled CIE 1931 table has one row per whole nanometer from 360 to 830.
        let wavelengths = 360...830
        let lines = csv.split(whereSeparator: \.isNewline)
        guard lines.count == wavelengths.count else {
            throw invalid("The CIE standard observer dataset is invalid.")
        }
        return try zip(wavelengths, lines).map { wavelength, line in
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            let row = fields.compactMap { Double($0) }
            guard fields.count == 4, row.count == 4, row.allSatisfy(\.isFinite),
                  row[0] == Double(wavelength) else {
                throw invalid("The CIE standard observer dataset is invalid.")
            }
            return row
        }
    }

    static func reading(spectrum: [Double], grid: NativeSpectralGrid = .standard,
                        slitFunctionID: String? = nil) throws -> NativeMeterReading {
        let xyz = try tristimulus(spectrum: spectrum, grid: grid)
        return NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z, spectrum: spectrum, spectralGrid: grid,
                                  minimumChromaticityLuminance: NativeI1Pro3Plus.displayLuminanceRange.lowerBound,
                                  slitFunctionID: slitFunctionID)
    }

    static func tristimulus(spectrum: [Double], grid: NativeSpectralGrid) throws -> SIMD3<Double> {
        guard spectrum.count == grid.sampleCount, spectrum.allSatisfy(\.isFinite) else { throw invalid("The meter produced an invalid spectrum.") }
        let observer = try curves.get()
        var xyz = SIMD3<Double>.zero
        // Split each spectral interval at the observer's 1 nm knots. On each
        // resulting interval both curves are linear, so their product is quadratic.
        let firstWavelength = Int(observer[0][0])
        func observerValue(_ index: Int) -> SIMD3<Double> {
            let row = observer[index - firstWavelength]
            return SIMD3(row[1], row[2], row[3])
        }
        for band in 0..<(grid.sampleCount - 1) {
            let start = grid.startNanometers + Double(band) * grid.spacingNanometers
            let end = grid.startNanometers + Double(band + 1) * grid.spacingNanometers
            let slope = (spectrum[band + 1] - spectrum[band]) / (end - start)
            var left = start
            while left < end {
                let nm = Int(floor(left))
                let right = min(end, Double(nm + 1))
                let base = observerValue(nm)
                let delta = observerValue(nm + 1) - base
                let c0 = base + (left - Double(nm)) * delta
                let c1 = base + (right - Double(nm)) * delta
                let s0 = spectrum[band] + (left - start) * slope
                let s1 = spectrum[band] + (right - start) * slope
                // Exact integral of the two linear factors. 0.683 converts mW to photometric units.
                xyz += (0.683 * (right - left) / 6) * ((2 * s0 + s1) * c0 + (s0 + 2 * s1) * c1)
                left = right
            }
        }
        guard xyz.allFinite else { throw invalid("The spectrum exceeds the supported XYZ range.") }
        return xyz
    }
}
