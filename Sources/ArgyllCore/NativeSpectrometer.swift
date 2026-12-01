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

public struct NativeMeterReading: Codable, Sendable {
    public let x: Double
    public let y: Double
    public let z: Double
    public let spectrum: [Double]
    public let spectralGrid: NativeSpectralGrid?
    public let minimumChromaticityLuminance: Double

    init(x: Double, y: Double, z: Double, spectrum: [Double], spectralGrid: NativeSpectralGrid? = nil,
         minimumChromaticityLuminance: Double) {
        self.x = x
        self.y = y
        self.z = z
        self.spectrum = spectrum
        self.spectralGrid = spectralGrid
        self.minimumChromaticityLuminance = minimumChromaticityLuminance
    }

    public var chromaticityX: Double? { chromaticity?.x }
    public var chromaticityY: Double? { chromaticity?.y }

    var chromaticity: SIMD2<Double>? {
        let total = x + y + z
        guard y > 0, y >= minimumChromaticityLuminance, x >= 0, z >= 0, total.isFinite else { return nil }
        return SIMD2(x, y) / total
    }
}

public actor NativeI1Pro3Plus {
    public struct Identity: Sendable {
        public let serial: UInt32
        public let firmware: String
    }

    public struct CalibrationReport: Sendable {
        public let wavelengthShifts: [Double]
        public let temperature: Double

        public var summary: String {
            let shifts = wavelengthShifts.map { String(format: "%.2f", $0) }.joined(separator: ", ")
            return "Tile wavelength offsets (detector samples): \(shifts). Board temperature: \(String(format: "%.2f", temperature)) °C."
        }
    }

    private var usb: MonitorUSB?
    private var factory: I1Pro3Factory?
    private var clock: Double = 0
    private var minimumTicks: UInt32 = 0
    private var calibration: DarkCalibration?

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
            throw invalid("Unsupported meter integration clock.")
        }
        let request = Data([0, 0, 0, 0, 0, 0x40, 0, 0])
        let rawFactory = try transport.exchange(0x24, payload: request, length: 16_384, timeout: 5)
        let factory = try I1Pro3Factory(data: rawFactory)
        let chip = try transport.readControl(0x26, length: 8)
        guard chip == factory.chipID else { throw invalid("Factory calibration belongs to a different meter.") }
        try Task.checkCancellation()
        self.usb = transport
        self.factory = factory
        minimumTicks = ticks
        clock = period
        return Identity(serial: factory.serial, firmware: "\(firmware[0]).\(firmware[1])")
    }

    @discardableResult
    public func calibrate() throws -> CalibrationReport {
        calibration = nil
        guard let usb, let factory else { throw invalid("Connect the i1Pro3 Plus first.") }
        guard try adapter(usb) == 5 else { throw invalid("Place the meter on its matching white calibration tile.") }

        let shortTicks = minimumTicks
        let longTicks = ticks(for: 2)
        let referenceTicks = ticks(for: factory.referenceExposure)
        let shortCount = min(180, max(16, Int(0.35 / seconds(shortTicks))))
        let short = try average(capture(usb, ticks: shortTicks, count: shortCount))
        let long = try average(capture(usb, ticks: longTicks, count: 2))
        // Request separate single-frame LED exposures. The meter can truncate longer illuminated bursts.
        let shifts = try (0..<3).map { _ in
            let dark = try average(capture(usb, ticks: referenceTicks, count: 4))
            let illuminated = try capture(usb, ticks: referenceTicks, count: 1, flags: 0x40)[0]
            let peak = zip(illuminated.dropFirst(), dark.dropFirst()).map(-)
            return try factory.wavelengthShift(measured: peak)
        }
        let shift = try Self.stableWavelengthShift(shifts)
        let shortAfter = try average(capture(usb, ticks: shortTicks, count: shortCount))
        guard try adapter(usb) == 5 else { throw invalid("Keep the spectrometer on the calibration tile until calibration completes.") }
        let shortAverage = zip(short, shortAfter).map { ($0 + $1) / 2 }
        for (frame, exposure) in [(shortAverage, seconds(shortTicks)), (long, seconds(longTicks))] {
            let limit = frame[0] + factory.darkFixedLimit + exposure * factory.darkVariableLimit
            let sensorMean = frame.dropFirst().reduce(0, +) / 128
            guard sensorMean < limit, frame.allSatisfy({ $0 < 65_535 }) else {
                throw invalid("Too much light reached the sensor during dark calibration. Reseat the meter on the tile.")
            }
        }
        let elapsed = seconds(longTicks) - seconds(shortTicks)
        let slopes = zip(long, shortAverage).map { ($0 - $1) / elapsed }
        let offsets = zip(shortAverage, slopes).map { $0 - $1 * seconds(shortTicks) }
        guard offsets[0] > 0 else { throw invalid("The dark reference has an invalid shield level.") }
        let temperature = try temperature(usb)
        calibration = DarkCalibration(offsets: offsets, slopes: slopes, shift: shift, temperature: temperature,
                                      created: ContinuousClock.now)
        return CalibrationReport(wavelengthShifts: shifts, temperature: temperature)
    }

    static func stableWavelengthShift(_ shifts: [Double]) throws -> Double {
        let sorted = shifts.sorted()
        // This permits several search steps of repeat variation while rejecting a subpixel jump.
        guard sorted.count == 3, sorted.allSatisfy(\.isFinite), sorted[2] - sorted[0] <= 0.12 else {
            throw invalid("The tile’s wavelength readings disagree. Reseat the spectrometer on its matching tile and calibrate again.")
        }
        return sorted[1]
    }

    public func measure(grid: NativeSpectralGrid = .standard) throws -> NativeMeterReading {
        let spectra = try captureSpectra(includeFine: grid == .fine)
        return try CIE1931.reading(spectrum: grid == .standard ? spectra.standard : spectra.fine, grid: grid)
    }

    /// Both reconstructions use the same exposure, dark correction, and raw detector samples.
    public func measureSpectralPair() throws -> (standard: NativeMeterReading, fine: NativeMeterReading) {
        let spectra = try captureSpectra(includeFine: true)
        return (try CIE1931.reading(spectrum: spectra.standard),
                try CIE1931.reading(spectrum: spectra.fine, grid: .fine))
    }

    private func captureSpectra(includeFine: Bool) throws -> (standard: [Double], fine: [Double]) {
        guard let usb, let factory, let calibration else { throw invalid("Calibrate the meter on its tile first.") }
        guard calibration.created.duration(to: .now) < .seconds(30 * 60) else {
            throw invalid("The spectrometer calibration expired. Recalibrate on its tile.")
        }
        guard try adapter(usb) == 1 else { throw invalid("Remove the calibration tile or ambient adapter and place the meter against the screen.") }
        let boardTemperature = try temperature(usb)
        guard abs(boardTemperature - calibration.temperature) <= 4 else {
            throw invalid("The meter temperature changed. Recalibrate on its tile.")
        }
        let previewCount = min(80, max(8, Int(0.12 / seconds(minimumTicks))))
        let preview = try average(capture(usb, ticks: minimumTicks, count: previewCount))
        let previewDark = calibration.dark(shield: preview[0], seconds: seconds(minimumTicks))
        let maximum = zip(preview.dropFirst(), previewDark).map(-).max() ?? 0
        guard maximum < factory.saturation else { throw invalid("The spectrometer saturated at its shortest exposure.") }
        let desired = seconds(minimumTicks) * (0.64 * factory.saturation / max(1, maximum))
        var exposureTicks = ticks(for: min(2, desired))
        for _ in 0..<3 {
            let exposure = seconds(exposureTicks)
            let sampleCount = min(200, max(2, Int(ceil(1.0 / exposure))))
            let frames = try capture(usb, ticks: exposureTicks, count: sampleCount)
            let shield = frames.reduce(0.0) { $0 + $1[0] } / Double(frames.count)
            let dark = calibration.dark(shield: shield, seconds: exposure)
            if frames.contains(where: { zip($0.dropFirst(), dark).contains(where: { $0 - $1 >= factory.saturation }) }) {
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
                                          includeFine: includeFine)
            try Task.checkCancellation()
            return spectra
        }
        throw invalid("The spectrometer saturated. Lower the displayed patch brightness and retry.")
    }

    public func close() {
        calibration = nil
        factory = nil
        usb = nil
    }

    private func capture(_ usb: MonitorUSB, ticks: UInt32, count: Int, flags: UInt32 = 0) throws -> [[Double]] {
        try Task.checkCancellation()
        let words = [UInt32(count), ticks, flags].map(\.littleEndian)
        let payload = words.withUnsafeBytes { Data($0) }
        let bytes = [UInt8](try usb.exchange(0x27, payload: payload, length: UInt(count * 268),
                                            timeout: 2 + Double(count) * seconds(ticks)))
        guard bytes.count == count * 268 else { throw invalid("The spectrometer returned an incomplete sample burst.") }
        let status = [UInt8](try usb.readControl(0x2b, length: 4))
        guard status.count == 4, status.little32(0) == 0 else { throw invalid("The spectrometer reported a measurement error.") }
        try Task.checkCancellation()
        return stride(from: 0, to: bytes.count, by: 268).map { offset in
            var shield = 0.0
            for cell in 0..<5 { shield += Double(bytes.little16(offset + 2 * cell)) }
            let pixels = (0..<128).map { cell in Double(bytes.little16(offset + 12 + 2 * cell)) }
            return [shield / 5] + pixels
        }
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

struct I1Pro3Factory {
    let chipID: Data
    let serial: UInt32
    let saturation: Double
    let darkFixedLimit: Double
    let darkVariableLimit: Double
    let referenceExposure: Double
    private let maximumWavelengthError: Double
    private let thermalSlope: Double
    private let wavelengths: [Double]
    private let referenceSpectrum: [Double]
    private let gains: [Double]
    private let linearity: [Double]
    private let strayLight: [Double]

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count == 16_384, bytes.big32(4) == 1,
              Self.checksum(bytes[4..<24]) == bytes.big32(0) else {
            throw invalid("The meter reported unsupported or damaged calibration memory.")
        }
        let base = Int(bytes.big16(0x10))
        let end = base + 0x2c50
        guard base >= 24, end <= bytes.count,
              Self.checksum(bytes[base + 4..<base + 0x298] + bytes[base + 0x2b0..<end]) == bytes.big32(base),
              bytes.big32(base + 0x2b0) == 0x20, bytes.big32(base + 0x2c0) & 0x30 == 0x30 else {
            throw invalid("This driver requires a revision-1 i1Pro3 Plus with intact factory calibration.")
        }
        func number(_ offset: Int) -> Double { Double(Float(bitPattern: bytes.big32(base + offset))) }
        self.chipID = Data(bytes[base + 0x2b8..<base + 0x2c0])
        self.serial = bytes.big32(base + 0x28c)
        self.saturation = Double(bytes.big32(base + 0x288))
        self.darkFixedLimit = number(0x2cc)
        self.darkVariableLimit = number(0x2c8)
        self.referenceExposure = number(0x284)
        self.maximumWavelengthError = number(0x4f0)
        self.thermalSlope = number(0x2c4c)
        self.wavelengths = (0..<128).map { number(0x1124 + 4 * $0) }
        self.referenceSpectrum = (0..<128).map { Double(bytes.big16(base + 0x2f0 + 2 * $0)) }
        self.gains = (0..<36).map { number(0x13c + 4 * $0) }
        self.linearity = (0..<4).map { number(0x0c + 4 * $0) }
        let scale = number(0xf20)
        self.strayLight = (0..<(36 * 36)).map { index in
            let encoded = Int16(bitPattern: UInt16(bytes.big16(base + 0x500 + 2 * index)))
            return Double(encoded) * scale / 32_767
        }
        guard (1_000...65_535).contains(saturation), (0.01...0.5).contains(referenceExposure),
              (0.1...10).contains(maximumWavelengthError), abs(thermalSlope) < 1,
              darkFixedLimit.isFinite, darkVariableLimit.isFinite, scale.isFinite,
              wavelengths.first! < 373, wavelengths.last! > 737,
              zip(wavelengths, wavelengths.dropFirst()).allSatisfy({ $0 < $1 }),
              gains.allSatisfy({ $0.isFinite && $0 > 0 }), linearity.allSatisfy(\.isFinite) else {
            throw invalid("The factory calibration contains invalid optical coefficients.")
        }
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

    func wavelengthShift(measured: [Double]) throws -> Double {
        let referenceMax = referenceSpectrum.max() ?? 0
        let measuredMax = measured.max() ?? 0
        guard referenceMax > 500, measuredMax > 500, measuredMax < saturation else {
            throw invalid("The wavelength-reference signal was too weak or saturated.")
        }
        let peakBins = referenceSpectrum.indices.filter { referenceSpectrum[$0] > referenceMax * 0.15 }
        let measuredShape = measured.map { $0 / measuredMax }
        let maxShift = min(maximumWavelengthError, 8) / 2.5
        let candidates = stride(from: -maxShift, through: maxShift, by: 0.02).map { shift in
            let error = peakBins.reduce(0.0) {
                let expected = referenceSpectrum[$1] / referenceMax
                let observed = Self.interpolate(measuredShape, index: Double($1) + shift)
                return $0 + pow(expected - observed, 2)
            }
            return (shift, error / Double(peakBins.count))
        }
        guard let best = candidates.min(by: { $0.1 < $1.1 }),
              abs(best.0) < maxShift - 0.03, best.1 < 0.02,
              let peak = referenceSpectrum.firstIndex(of: referenceMax) else {
            throw invalid("The wavelength reference disagrees with factory calibration. Reseat the meter and retry.")
        }
        let cell = Double(127 - peak)
        guard abs(Self.interpolate(wavelengths, index: cell - best.0) - wavelengths[Int(cell)]) <= maximumWavelengthError else {
            throw invalid("The wavelength reference drift exceeds the factory limit.")
        }
        return best.0
    }

    func spectra(counts: [Double], shift: Double, deltaTemperature: Double,
                 includeFine: Bool) -> (standard: [Double], fine: [Double]) {
        let calibrated = wavelengths.indices.map {
            Self.interpolate(wavelengths, index: Double($0) + shift) + thermalSlope * deltaTemperature
        }
        return Self.reconstructSpectra(detector: Array(counts.reversed()), wavelengths: calibrated,
                                       gains: gains, strayLight: strayLight, includeFine: includeFine)
    }

    static func reconstructSpectra(detector: [Double], wavelengths: [Double], gains: [Double],
                                   strayLight: [Double], includeFine: Bool) -> (standard: [Double], fine: [Double]) {
        func bands(on grid: NativeSpectralGrid) -> [Double] {
            let width = grid.spacingNanometers
            return (0..<grid.sampleCount).map { band in
                let center = grid.startNanometers + Double(band) * width
                // Sample the calibrated detector curve with a normalized triangular filter.
                return (0..<80).reduce(0.0) { sum, step in
                    let delta = ((Double(step) + 0.5) / 40 - 1) * width
                    let sensor = interpolateSpectrum(at: center + delta, wavelengths: wavelengths, values: detector)
                    return sum + sensor * (1 - abs(delta) / width) / 40
                }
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
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).map { line in
            let row = line.split(separator: ",").compactMap { Double($0) }
            guard row.count == 4 else { throw invalid("The CIE standard observer dataset is invalid.") }
            return row
        }
    }

    static func reading(spectrum: [Double], grid: NativeSpectralGrid = .standard) throws -> NativeMeterReading {
        guard spectrum.count == grid.sampleCount, spectrum.allSatisfy(\.isFinite) else { throw invalid("The meter produced an invalid spectrum.") }
        let observer = try curves.get()
        var xyz = SIMD3<Double>.zero
        for row in observer where (grid.startNanometers...grid.endNanometers).contains(row[0]) {
            let band = (row[0] - grid.startNanometers) / grid.spacingNanometers
            let index = min(grid.sampleCount - 2, Int(band))
            let intensity = spectrum[index] + (band - Double(index)) * (spectrum[index + 1] - spectrum[index])
            let edgeWeight = row[0] == grid.startNanometers || row[0] == grid.endNanometers ? 0.5 : 1.0
            // Factory radiance is in mW/(m²·sr·nm); photopic efficacy is 0.683 lm/mW.
            // The observer table is sampled at 1 nm, so each integration step is 1 nm.
            xyz += (0.683 * intensity * edgeWeight) * SIMD3(row[1], row[2], row[3])
        }
        return NativeMeterReading(x: xyz.x, y: xyz.y, z: xyz.z, spectrum: spectrum, spectralGrid: grid,
                                  minimumChromaticityLuminance: 0.2)
    }
}
