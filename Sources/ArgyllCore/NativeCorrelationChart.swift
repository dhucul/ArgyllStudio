import Foundation

public enum NativeCorrelationChart {
    static let referenceGridKeyword = "REFERENCE_SPECTRAL_GRID"

    static func spectralFields(for grid: NativeSpectralGrid) -> [String] {
        // CGATS names bands by the nearest whole nanometer. The count and range define the exact grid.
        (0..<grid.sampleCount).map { band in
            let wavelength = grid.startNanometers + Double(band) * grid.spacingNanometers
            return String(format: "SPEC_%03d", Int(wavelength.rounded()))
        }
    }

    private typealias Patch = (rgb: SIMD3<Double>, role: MonitorMeasurements.PatchRole)

    private static let chart: [Patch] = {
        let white: Patch = (SIMD3(repeating: 1), .check)
        var chart = Array(repeating: white, count: 3)
        for level in [0.30, 0.60, 1.0] {
            chart += [(SIMD3(level, 0, 0), .fit), (SIMD3(0, level, 0), .fit), (SIMD3(0, 0, level), .fit)]
        }
        for level in [0.50, 0.85] {
            chart += [(SIMD3(level, level, 0), .fit), (SIMD3(level, 0, level), .fit), (SIMD3(0, level, level), .fit)]
        }
        chart += [0.15, 0.28, 0.45, 0.64, 0.84, 0.96].map { (SIMD3(repeating: $0), .fit) }
        chart += [(SIMD3(repeating: 0.34), .check), (SIMD3(repeating: 0.74), .check),
                  (SIMD3(0.71, 0.38, 0.23), .check), (SIMD3(0.25, 0.76, 0.59), .check)]
        for _ in 0..<3 {
            chart += [0.04, 0.06, 0.08, 0.10].map { (SIMD3(repeating: $0), .shadow) }
        }
        return chart + Array(repeating: white, count: 3)
    }()

    public static let patches = chart.map(\.rgb)

    public struct WhiteComparison: Codable {
        public let chartCCT: Double?
        public let spotCCT: Double?
        public let chromaticityDifference: Double

        // Use chromaticity in both axes. A CCT-only limit can miss a green or magenta shift.
        public var agrees: Bool { chromaticityDifference <= 0.0008 }
    }

    public static func compareWhite(chart readings: [NativeMeterReading], spot: [NativeMeterReading],
                                    using fit: MonitorCorrelation? = nil, observer: NativeObserver = .standard) throws -> WhiteComparison {
        guard readings.count == chart.count, spot.count >= 3 else {
            throw ArgumentError.invalid("Finish the chart and three independent white readings before comparing them.")
        }
        let white = SIMD3<Double>(repeating: 1)
        let chartWhite = zip(chart, readings).filter { $0.0.rgb == white }.map(\.1)
        func meanWhite(_ samples: [NativeMeterReading]) throws -> SIMD3<Double> {
            guard samples.allSatisfy({ $0.chromaticity != nil }) else {
                throw ArgumentError.invalid("A white patch reading has no usable chromaticity. Check the meter placement and repeat the measurements.")
            }
            return samples.reduce(SIMD3<Double>.zero) { $0 + SIMD3($1.x, $1.y, $1.z) } / Double(samples.count)
        }
        let chartMean = try meanWhite(chartWhite)
        let chartXYZ = fit?.corrected(chartMean) ?? chartMean
        let spotXYZ = try meanWhite(spot)
        guard chartXYZ.x >= 0, chartXYZ.z >= 0,
              let difference = monitorChromaticityError(chartXYZ, spotXYZ), difference.isFinite else {
            throw ArgumentError.invalid("Could not compare the chart with the independent white readings.")
        }
        func cct(_ xyz: SIMD3<Double>) -> Double? {
            let total = xyz.x + xyz.y + xyz.z
            return observer.temperature(for: SIMD2(xyz.x / total, xyz.y / total))
        }
        return WhiteComparison(chartCCT: cct(chartXYZ), spotCCT: cct(spotXYZ), chromaticityDifference: difference)
    }

    public struct WhiteCheck {
        public let sampleCount: Int
        public let rawError: Double
        public let correctedError: Double
    }

    public static func ti3(readings: [NativeMeterReading], meter: String, serial: String?, display: String,
                           displayUUID: String, presetID: String, spectral: Bool) throws -> String {
        let grid = spectral ? readings.first?.spectralGrid : nil
        let slitFunctionID = readings.first?.slitFunctionID
        let observer = readings.first?.observer ?? NativeObserver.standard.identity
        guard readings.count == chart.count, !spectral || grid != nil,
              slitFunctionID.map({ grid == .fine && SlitFunction.isIdentifier($0) }) ?? true,
              readings.allSatisfy({ reading in
                  guard (reading.observer ?? NativeObserver.standard.identity) == observer,
                        reading.slitFunctionID == slitFunctionID, reading.xyz.allFinite, reading.photometricY.isFinite else {
                      return false
                  }
                  guard let grid else { return reading.spectrum.isEmpty }
                  return reading.spectralGrid == grid && reading.spectrum.count == grid.sampleCount
                      && reading.spectrum.allSatisfy(\.isFinite)
              }) else {
            throw ArgumentError.invalid("A complete native chart needs finite measurements at every patch.")
        }
        func value(_ text: String) -> String {
            text.replacingOccurrences(of: "\"", with: "'").components(separatedBy: .newlines).joined(separator: " ")
        }
        let role = MonitorMeasurements.PatchRole.field
        let correctionStatus = "SLIT_CORRECTION_APPLIED"
        let patchKeyword = NativePatchProtocol.chartKeyword
        var fields = ["SAMPLE_ID", "RGB_R", "RGB_G", "RGB_B", "XYZ_X", "XYZ_Y", "XYZ_Z", role]
        var lines = ["CTI3", "DESCRIPTOR \"Direct USB monitor correlation\"", "ORIGINATOR \"Argyll Studio Direct USB\"",
                     "DEVICE_CLASS \"DISPLAY\"", "COLOR_REP \"RGB_XYZ\"", "DISPLAY \"\(value(display))\"",
                     "KEYWORD \"DISPLAY_UUID\"", "DISPLAY_UUID \"\(value(displayUUID))\"",
                     "KEYWORD \"DISPLAY_PRESET_ID\"", "DISPLAY_PRESET_ID \"\(value(presetID))\"",
                     "KEYWORD \"\(patchKeyword)\"", "\(patchKeyword) \"\(NativePatchProtocol.identifier)\"",
                     "TARGET_INSTRUMENT \"\(value(meter))\"", "KEYWORD \"OBSERVER\"", "OBSERVER \"\(observer.id)\"",
                     "INSTRUMENT_TYPE_SPECTRAL \"\(spectral ? "YES" : "NO")\"", "NORMALIZED_TO_Y_100 \"NO\"",
                     "DISPLAY_TYPE_BASE_ID \"1\"", "DISPLAY_TYPE_REFRESH \"NO\""]
        if let serial { lines += ["KEYWORD \"TARGET_INSTRUMENT_SERIAL\"", "TARGET_INSTRUMENT_SERIAL \"\(value(serial))\""] }
        if !observer.isStandard {
            let key = NativeObserver.hashKeyword
            lines += ["KEYWORD \"\(key)\"", "\(key) \"\(observer.sha256)\"", "KEYWORD \"PHOTOMETRIC_Y\""]
            fields.append("PHOTOMETRIC_Y")
        }
        if let slitFunctionID {
            let key = SlitFunction.keyword
            lines += ["KEYWORD \"\(key)\"", "\(key) \"\(slitFunctionID)\"", "KEYWORD \"\(correctionStatus)\""]
            fields.append(correctionStatus)
        }
        if let grid {
            fields += spectralFields(for: grid)
            lines += ["SPECTRAL_BANDS \"\(grid.sampleCount)\"", "SPECTRAL_START_NM \"\(Int(grid.startNanometers))\"",
                      "SPECTRAL_END_NM \"\(Int(grid.endNanometers))\"", "SPECTRAL_NORM \"1\"",
                      "KEYWORD \"\(referenceGridKeyword)\"", "\(referenceGridKeyword) \"\(grid.rawValue)\""]
        } else {
            let engine = ColorimeterMeasurementEngine.keyword
            lines += ["KEYWORD \"\(engine)\"", "\(engine) \"\(ColorimeterMeasurementEngine.directUSB.rawValue)\""]
        }
        lines += ["KEYWORD \"\(role)\"", "NUMBER_OF_FIELDS \(fields.count)", "BEGIN_DATA_FORMAT", fields.joined(separator: " "),
                  "END_DATA_FORMAT", "NUMBER_OF_SETS \(readings.count)", "BEGIN_DATA"]
        for (index, sample) in zip(chart, readings).enumerated() {
            let (patch, reading) = sample
            let rgb = (0..<3).map { patch.rgb[$0] * 100 }
            let values = (rgb + [reading.x, reading.y, reading.z]).map { String($0) }
            var row = [String(index + 1)] + values + [patch.role.rawValue]
            if !observer.isStandard { row.append(String(reading.photometricY)) }
            if slitFunctionID != nil { row.append(reading.slitCorrectionApplied.map { $0 ? "YES" : "NO" } ?? "UNKNOWN") }
            row += reading.spectrum.map { String($0) }
            lines.append(row.joined(separator: " "))
        }
        return (lines + ["END_DATA", ""]).joined(separator: "\n")
    }

    public static func validate(reference: [NativeMeterReading], colorimeter: [NativeMeterReading], using fit: MonitorCorrelation)
        throws -> (white: WhiteCheck?, csv: String) {
        guard reference.count == chart.count, colorimeter.count == chart.count else {
            throw ArgumentError.invalid("Both meters must finish the same native chart before validating the matrix.")
        }
        let header = "R %,G %,B %,Reference Y (cd/m²),Raw Y (cd/m²),Corrected Y (cd/m²)," + fit.chromaticityCSVHeaders
        var lines = [header]
        var whiteErrors: [SIMD2<Double>] = []
        for (index, patch) in chart.enumerated() where patch.role != .fit {
            let r = reference[index], c = colorimeter[index]
            let ref = SIMD3(r.x, r.y, r.z), raw = SIMD3(c.x, c.y, c.z)
            let corrected = fit.corrected(raw)
            let inRange = r.photometricY >= r.minimumChromaticityLuminance
            let standardRef = fit.referenceObserverID == nil ? ref : r.standardXYZ
            let rawError = inRange ? standardRef.flatMap { monitorChromaticityError(raw, $0) } : nil
            let correctedError = inRange ? monitorChromaticityError(corrected, ref) : nil
            if patch.rgb == SIMD3(repeating: 1), let rawError, let correctedError {
                whiteErrors.append(SIMD2(rawError, correctedError))
            }
            let correctedY = fit.correctedPhotometricY(raw, correctedY: corrected.y)
            let values = (0..<3).map { patch.rgb[$0] * 100 } + [r.photometricY, raw.y, correctedY]
            lines.append((values.map { String($0) } + [rawError, correctedError].map { $0.map { String($0) } ?? "" })
                .joined(separator: ","))
        }
        let white: WhiteCheck?
        if whiteErrors.isEmpty {
            white = nil
        } else {
            let mean = whiteErrors.reduce(.zero, +) / Double(whiteErrors.count)
            white = WhiteCheck(sampleCount: whiteErrors.count, rawError: mean.x, correctedError: mean.y)
        }
        return (white, (lines + [""]).joined(separator: "\n"))
    }
}
