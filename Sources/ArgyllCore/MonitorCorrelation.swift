import Foundation
import simd

public struct MonitorMeasurements {
    enum PatchRole: String {
        case fit = "FIT", shadow = "SHADOW", check = "VALIDATION"
        static let field = "PATCH_ROLE"
    }

    public let instrument: String
    let metadata: [String: String]
    public let referenceColorimetry: NativeCorrelationReferenceColorimetry
    public var nativeReferenceObserverID: String? {
        guard let id = metadata["OBSERVER"], let hash = metadata[NativeObserver.hashKeyword],
              [CIEObserver.cie2015Two.rawValue, CIEObserver.cie2015Ten.rawValue,
               ObserverFile.appleSelection, ObserverFile.customSelection].contains(id),
              hash.count == 64, hash.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return id
    }
    let photometricReadings: [SIMD3<Double>: [Double]]
    private let spectra: [SIMD3<Double>: [[Double]]]
    private let spectralGrid: NativeSpectralGrid?
    let readings: [SIMD3<Double>: [SIMD3<Double>]]
    let roles: [SIMD3<Double>: PatchRole]?

    public init(url: URL) throws {
        let data = try MeasurementFile.read(url, maximum: 16_777_216, label: "monitor measurement")
        guard let text = String(data: data, encoding: .utf8) else {
            throw ArgumentError.invalid("Display measurements must be UTF-8 text.")
        }
        try self.init(text: text)
    }

    public init(text: String) throws {
        let table = try CGATSTable(text: text, signatures: ["CTI3"], context: "Monitor measurements", allowsCalibration: true)
        let fields = table.fields.count
        let columns = ["RGB_R", "RGB_G", "RGB_B", "XYZ_X", "XYZ_Y", "XYZ_Z"].compactMap { table.fields.firstIndex(of: $0) }
        guard table.metadata["DEVICE_CLASS"] == "DISPLAY", table.metadata["COLOR_REP"] == "RGB_XYZ",
              columns.count == 6, Set(table.fields).count == fields,
              let instrument = table.metadata["TARGET_INSTRUMENT"], !instrument.isEmpty,
              table.metadata["NUMBER_OF_FIELDS"].flatMap(Int.init) == fields,
              let rows = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init),
              rows > 0, rows <= 20_000, table.samples.count == rows * fields else {
            throw ArgumentError.invalid("Use a display .ti3 with an instrument name, RGB patch values and XYZ measurements.")
        }
        let scale: Double
        switch table.metadata["NORMALIZED_TO_Y_100"] ?? "YES" {
        case "NO": scale = 1
        case "YES":
            let white = table.metadata["LUMINANCE_XYZ_CDM2"]?.split(whereSeparator: \.isWhitespace) ?? []
            guard white.count == 3, white.allSatisfy({ Double($0)?.isFinite == true }),
                  let y = Double(white[1]), y > 0 else {
                throw ArgumentError.invalid("Normalized .ti3 readings need the measured white luminance to recover absolute XYZ.")
            }
            scale = y / 100
        default: throw ArgumentError.invalid("The .ti3 file has an invalid NORMALIZED_TO_Y_100 value.")
        }
        let roleColumn = table.fields.firstIndex(of: PatchRole.field)
        let photometricColumn = table.fields.firstIndex(of: "PHOTOMETRIC_Y")
        // Standard-observer Direct USB charts use XYZ_Y for luminance and still declare spectra.
        let grid = try table.metadata[NativeCorrelationChart.referenceGridKeyword].map { value in
            guard let grid = NativeSpectralGrid(rawValue: value) else {
                throw ArgumentError.invalid("The native reference chart declares an unknown spectral grid.")
            }
            return grid
        }
        let spectralColumns = grid.map { grid in
            NativeCorrelationChart.spectralFields(for: grid).compactMap { table.fields.firstIndex(of: $0) }
        } ?? []
        let referenceColorimetry: NativeCorrelationReferenceColorimetry
        if let value = table.metadata[NativeCorrelationReferenceColorimetry.keyword] {
            guard let mode = NativeCorrelationReferenceColorimetry(rawValue: value), mode == .i1ProfilerModel,
                  photometricColumn != nil, grid == .standard, table.metadata["INSTRUMENT_TYPE_SPECTRAL"] == "YES",
                  table.metadata["NORMALIZED_TO_Y_100"] == "NO",
                  NativeCorrelationReferenceColorimetry.supportsModel(table.metadata) else {
                throw ArgumentError.invalid("The i1Profiler reference needs absolute XYZ, measured luminance, and uncorrected CIE 1931 2° 10 nm spectra.")
            }
            referenceColorimetry = mode
        } else {
            referenceColorimetry = .directUSB
        }
        if let grid {
            guard spectralColumns.count == grid.sampleCount,
                  table.metadata["SPECTRAL_BANDS"].flatMap(Int.init) == grid.sampleCount,
                  table.metadata["SPECTRAL_START_NM"].flatMap(Double.init) == grid.startNanometers,
                  table.metadata["SPECTRAL_END_NM"].flatMap(Double.init) == grid.endNanometers,
                  table.metadata["SPECTRAL_NORM"].flatMap(Double.init) == 1 else {
                throw ArgumentError.invalid("The native reference chart is missing its declared spectral data.")
            }
        }
        var photometric: [SIMD3<Double>: [Double]] = [:]
        var spectra: [SIMD3<Double>: [[Double]]] = [:]
        var patches: [SIMD3<Double>: [SIMD3<Double>]] = [:]
        var roles: [SIMD3<Double>: PatchRole] = [:]
        for row in 0..<rows {
            try Task.checkCancellation()
            let values = columns.compactMap { Double(table.samples[row * fields + $0]) }
            guard values.count == 6, values[0..<3].allSatisfy({ (0...100).contains($0) }) else {
                throw ArgumentError.invalid("Invalid RGB or XYZ at .ti3 row \(row + 1).")
            }
            let xyz = SIMD3(values[3], values[4], values[5]) * scale
            guard (0..<3).allSatisfy({ xyz[$0].isFinite && abs(xyz[$0]) <= 1_000_000 }) else {
                throw ArgumentError.invalid("XYZ is outside the supported range at .ti3 row \(row + 1).")
            }
            let rgb = SIMD3(values[0], values[1], values[2])
            if let photometricColumn {
                guard let y = Double(table.samples[row * fields + photometricColumn]), y.isFinite else {
                    throw ArgumentError.invalid("Invalid photometric Y at .ti3 row \(row + 1).")
                }
                photometric[rgb, default: []].append(y)
            }
            if let grid {
                let spectrum = spectralColumns.compactMap { Double(table.samples[row * fields + $0]) }
                guard spectrum.count == grid.sampleCount, spectrum.allSatisfy(\.isFinite) else {
                    throw ArgumentError.invalid("Invalid spectrum at .ti3 row \(row + 1).")
                }
                spectra[rgb, default: []].append(spectrum)
            }
            if let roleColumn {
                guard let role = PatchRole(rawValue: table.samples[row * fields + roleColumn]),
                      roles[rgb] == nil || roles[rgb] == role else {
                    throw ArgumentError.invalid("Invalid or inconsistent patch role at .ti3 row \(row + 1).")
                }
                roles[rgb] = role
            }
            patches[rgb, default: []].append(xyz)
        }
        self.instrument = instrument
        self.metadata = table.metadata
        self.referenceColorimetry = referenceColorimetry
        self.photometricReadings = photometric
        self.spectra = spectra
        self.spectralGrid = grid
        self.readings = patches
        self.roles = roleColumn == nil ? nil : roles
    }

    fileprivate func standardReadings(at rgb: SIMD3<Double>) throws -> [SIMD3<Double>]? {
        guard let spectralGrid, let readings = spectra[rgb] else { return nil }
        return try readings.map { try CIE1931.tristimulus(spectrum: $0, grid: spectralGrid) }
    }
}

public struct MonitorCorrelation {
    public struct PatchResult {
        public let rgb: SIMD3<Double>
        public let reference: SIMD3<Double>
        public let raw: SIMD3<Double>
        public let corrected: SIMD3<Double>
        public let referencePhotometricY: Double
        public let correctedPhotometricY: Double
        public let referenceCount: Int
        public let colorimeterCount: Int
        public let referenceYDeviation: Double?
        public let colorimeterYDeviation: Double?
        public let isNearBlackValidation: Bool
        public let isBelowReferenceRange: Bool
        public let rawChromaticityError: Double?
        public let correctedChromaticityError: Double?
    }

    public let matrix: [SIMD3<Double>]
    public let calibrationCurvesBypassed: Bool?
    private let photometricYRow: SIMD3<Double>?
    public let referenceObserverID: String?
    public let referenceColorimetry: NativeCorrelationReferenceColorimetry
    public var referenceObserverName: String {
        switch referenceObserverID {
        case ObserverFile.appleSelection: return "Apple CMF 2026"
        case ObserverFile.customSelection: return "Custom CMF"
        case let id?: return CIEObserver(rawValue: id)?.title ?? id
        case nil: return CIEObserver.cie1931.title
        }
    }
    public let patches: [PatchResult]
    public let referenceMinimumY: Double?
    public let fitPatchCount: Int
    public var validation: [PatchResult] { patches.filter(\.isNearBlackValidation) }
    public var validationCount: Int { validation.filter { !$0.isBelowReferenceRange }.count }
    public var nearBlackLuminanceError: (raw: Double, corrected: Double)? {
        let eligible = validation.filter { !$0.isBelowReferenceRange }
        guard !eligible.isEmpty else { return nil }
        let totals = eligible.reduce(SIMD2<Double>.zero) { sum, patch in
            sum + SIMD2(abs(patch.raw.y - patch.referencePhotometricY),
                        abs(patch.correctedPhotometricY - patch.referencePhotometricY))
        } / Double(eligible.count)
        return (totals.x, totals.y)
    }
    public var nearBlackChromaticityError: (raw: Double?, corrected: Double?) {
        let samples = validation
        return (Self.meanError(samples.compactMap(\.rawChromaticityError)),
                Self.meanError(samples.compactMap(\.correctedChromaticityError)))
    }

    static func meanError(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    public init(reference: MonitorMeasurements, colorimeter: MonitorMeasurements) throws {
        for key in ["DISPLAY_UUID", "DISPLAY_PRESET_ID"] {
            if let a = reference.metadata[key], let b = colorimeter.metadata[key], a != b {
                throw ArgumentError.invalid("Both charts must come from the same physical display and preset.")
            }
        }
        let curveKey = NativeCorrelationChart.bypassKeyword
        let curves = reference.metadata[curveKey]
        guard curves == colorimeter.metadata[curveKey], curves == nil || curves == "YES" || curves == "NO" else {
            throw ArgumentError.invalid("Both charts must use the same display calibration curve setting. Capture a matched pair of charts.")
        }
        let patchKeyword = NativePatchProtocol.chartKeyword
        guard reference.metadata[patchKeyword] == colorimeter.metadata[patchKeyword] else {
            throw ArgumentError.invalid("Both charts must use the same patch size, surround, and settling protocol. Capture a matched pair of charts.")
        }
        let referenceObservers = CorrectionDocument.declaredObservers(in: reference.metadata)
        let targetObservers = CorrectionDocument.declaredObservers(in: colorimeter.metadata)
        let referenceObserverID = reference.nativeReferenceObserverID
        let modeled = reference.referenceColorimetry == .i1ProfilerModel
        let validReference = referenceObserverID.map { id in
            referenceObservers.allSatisfy { $0 == id } && reference.photometricReadings.count == reference.readings.count
        } ?? referenceObservers.allSatisfy(CorrectionDocument.isStandardObserver)
        guard validReference, targetObservers.allSatisfy(CorrectionDocument.isStandardObserver) else {
            throw ArgumentError.invalid("Use a tagged Direct USB reference for an alternate observer and CIE 1931 XYZ from the uncorrected colorimeter.")
        }
        guard reference.metadata["INSTRUMENT_TYPE_SPECTRAL"] != "NO",
              colorimeter.metadata["INSTRUMENT_TYPE_SPECTRAL"] != "YES", colorimeter.referenceColorimetry == .directUSB,
              reference.instrument != colorimeter.instrument else {
            throw ArgumentError.invalid("Use spectrometer readings as the reference and separate, uncorrected colorimeter readings as the target.")
        }
        guard Set(reference.readings.keys) == Set(colorimeter.readings.keys) else {
            throw ArgumentError.invalid("The meters must measure the same RGB patches. Compare the two patch charts and display modes.")
        }
        guard reference.roles == colorimeter.roles else {
            throw ArgumentError.invalid("The two .ti3 files must give matching roles to the same RGB patches.")
        }
        if modeled, let peakY = reference.photometricReadings.values.joined().max() {
            try NativeCorrelationReferenceColorimetry.validateUpperLuminanceLimit(peakY)
        }

        // X-Rite specifies 0.2 cd/m² on a typical LCD for i1Pro 3/3 Plus emissive measurements.
        let minimumY = TextMatch.groups(#"i1\s*pro\s*3\b"#, in: reference.instrument) == nil ? nil : 0.2
        let pairs = try reference.readings.keys.sorted { lhs, rhs in
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            if lhs.y != rhs.y { return lhs.y < rhs.y }
            return lhs.z < rhs.z
        }.map { rgb in
            try Task.checkCancellation()
            let referenceValues = reference.readings[rgb]!
            let rawValues = colorimeter.readings[rgb]!
            let standardXYZ = try referenceObserverID == nil ? referenceValues : reference.standardReadings(at: rgb)
            let referenceYs = referenceObserverID == nil ? referenceValues.map(\.y) : reference.photometricReadings[rgb]!
            let rangeYs = modeled ? reference.photometricReadings[rgb]! : referenceYs
            if minimumY != nil, rangeYs.contains(where: { $0 > NativeI1Pro3Plus.displayLuminanceRange.upperBound }) {
                throw ArgumentError.invalid("The i1Pro 3 reference exceeds the display luminance range.")
            }
            if rgb == SIMD3(repeating: 100) {
                guard repeatableWhite(referenceValues, luminance: referenceYs), repeatableWhite(rawValues) else {
                    throw ArgumentError.invalid("The repeated white readings in a measurement file disagree. Repeat the chart.")
                }
            }
            return (rgb: rgb, reference: Self.average(referenceValues), raw: Self.average(rawValues),
                    standardXYZ: standardXYZ.map(Self.average), referenceYs: referenceYs,
                    referenceY: referenceYs.reduce(0, +) / Double(referenceYs.count), rawValues: rawValues,
                    holdout: rgb.x == rgb.y && rgb.y == rgb.z && rgb.x <= 10,
                    belowRange: rangeYs.contains { $0 < (minimumY ?? 0) })
        }
        let fit = pairs.filter {
            (reference.roles?[$0.rgb] ?? .fit) == .fit && !$0.holdout && !$0.belowRange && $0.reference.y > 0
        }
        guard fit.count >= 3, let maxY = fit.map(\.reference.y).max() else {
            throw ArgumentError.invalid("Measure independent red, green and blue patches above the meter’s low-light limit.")
        }
        // Balance dim and bright patches without allowing a noisy near-zero reading to dominate.
        let weights = fit.map { sqrt(maxY / max($0.reference.y, 0.05 * maxY)) }
        let target = zip(fit.map(\.raw), weights).map(*)
        let matrix = try Self.solve(target: target, reference: zip(fit.map(\.reference), weights).map(*))
        let photometricYRow: SIMD3<Double>?
        if referenceObserverID == nil {
            photometricYRow = nil
        } else {
            let physical = zip(fit, weights).map { patch, weight in SIMD3(0, weight * patch.referenceY, 0) }
            photometricYRow = try Self.solve(target: target, reference: physical)[1]
        }
        self.matrix = matrix
        calibrationCurvesBypassed = curves.map { $0 == "YES" }
        self.photometricYRow = photometricYRow
        self.referenceObserverID = referenceObserverID
        self.referenceColorimetry = reference.referenceColorimetry
        self.referenceMinimumY = minimumY
        self.fitPatchCount = fit.count
        self.patches = pairs.map { pair in
            let corrected = Self.apply(matrix, to: pair.raw)
            let correctedY = photometricYRow.map { dot($0, pair.raw) } ?? corrected.y
            return PatchResult(rgb: pair.rgb, reference: pair.reference, raw: pair.raw, corrected: corrected,
                               referencePhotometricY: pair.referenceY, correctedPhotometricY: correctedY,
                               referenceCount: pair.referenceYs.count, colorimeterCount: pair.rawValues.count,
                               referenceYDeviation: Self.deviation(pair.referenceYs, mean: pair.referenceY),
                               colorimeterYDeviation: Self.deviation(pair.rawValues.map(\.y), mean: pair.raw.y),
                               isNearBlackValidation: pair.holdout, isBelowReferenceRange: pair.belowRange,
                               rawChromaticityError: pair.belowRange ? nil : pair.standardXYZ.flatMap { monitorChromaticityError(pair.raw, $0) },
                               correctedChromaticityError: pair.belowRange ? nil : monitorChromaticityError(corrected, pair.reference))
        }
    }

    public func corrected(_ xyz: SIMD3<Double>) -> SIMD3<Double> { Self.apply(matrix, to: xyz) }

    func correctedPhotometricY(_ xyz: SIMD3<Double>, correctedY: Double) -> Double {
        photometricYRow.map { dot($0, xyz) } ?? correctedY
    }

    var chromaticityCSVHeaders: String {
        if referenceColorimetry == .i1ProfilerModel {
            return "Raw delta u'v' vs i1Profiler model,Corrected delta u'v' vs i1Profiler model"
        }
        return "Raw delta u'v' (CIE 1931),Corrected delta u'v' (\(referenceObserverName))"
    }

    var referenceYCSVHeader: String {
        referenceColorimetry == .i1ProfilerModel ? "i1Profiler model Y (cd/m²)" : "Reference Y (cd/m²)"
    }

    public func ccmx(name: String, display: String, technology: String, refresh: String,
                     reference: MonitorMeasurements, colorimeter: MonitorMeasurements) throws -> String {
        func value(_ text: String) -> String {
            text.replacingOccurrences(of: "\"", with: "'").components(separatedBy: .newlines).joined(separator: " ")
        }
        guard let base = colorimeter.metadata["DISPLAY_TYPE_BASE_ID"],
              let baseID = Int(base), baseID > 0 else {
            throw ArgumentError.invalid("The colorimeter file must identify the base display mode (DISPLAY_TYPE_BASE_ID) for a usable CCMX.")
        }
        var lines = ["CCMX", "DESCRIPTOR \"\(value(name))\"", "ORIGINATOR \"ArgyllStudio native correlation\"",
                     "INSTRUMENT \"\(value(colorimeter.instrument))\"", "REFERENCE \"\(value(reference.instrument))\"",
                     "DISPLAY \"\(value(display))\"", "DISPLAY_TYPE_BASE_ID \"\(baseID)\"",
                     "KEYWORD \"OBSERVER\"", "OBSERVER \"\(reference.nativeReferenceObserverID ?? "1931_2")\"", "COLOR_REP \"XYZ\""]
        if reference.nativeReferenceObserverID != nil, let hash = reference.metadata[NativeObserver.hashKeyword] {
            let key = NativeObserver.hashKeyword
            lines += ["KEYWORD \"\(key)\"", "\(key) \"\(hash)\""]
        }
        if let row = photometricYRow {
            let key = CorrectionDocument.photometricYKeyword
            lines += ["KEYWORD \"\(key)\"", "\(key) \"\(row.x) \(row.y) \(row.z)\""]
        }
        let key = ColorimeterMeasurementEngine.keyword
        let engine = ColorimeterMeasurementEngine.recorded(in: colorimeter.metadata)
        lines += ["KEYWORD \"\(key)\"", "\(key) \"\(engine.rawValue)\""]
        if !technology.isEmpty { lines.append("TECHNOLOGY \"\(value(technology))\"") }
        let gridKey = NativeCorrelationChart.referenceGridKeyword
        if let rawGrid = reference.metadata[gridKey], let grid = NativeSpectralGrid(rawValue: rawGrid) {
            lines += ["KEYWORD \"\(gridKey)\"", "\(gridKey) \"\(grid.rawValue)\""]
        }
        if referenceColorimetry == .i1ProfilerModel {
            let key = NativeCorrelationReferenceColorimetry.keyword
            lines += ["KEYWORD \"\(key)\"", "\(key) \"\(referenceColorimetry.rawValue)\""]
        }
        let slitKey = SlitFunction.keyword
        if let slit = reference.metadata[slitKey] {
            guard reference.metadata[gridKey] == NativeSpectralGrid.fine.rawValue, SlitFunction.isIdentifier(slit) else {
                throw ArgumentError.invalid("The reference chart contains invalid slit-function metadata.")
            }
            lines += ["KEYWORD \"\(slitKey)\"", "\(slitKey) \"\(slit)\""]
        }
        for key in ["DISPLAY_UUID", "DISPLAY_PRESET_ID", NativePatchProtocol.chartKeyword, NativeCorrelationChart.bypassKeyword] {
            if let confirmed = reference.metadata[key], !confirmed.isEmpty, colorimeter.metadata[key] == confirmed {
                lines += ["KEYWORD \"\(key)\"", "\(key) \"\(value(confirmed))\""]
            }
        }
        if let serial = colorimeter.metadata["TARGET_INSTRUMENT_SERIAL"] ?? colorimeter.metadata["INSTRUMENT_SERIAL"], !serial.isEmpty {
            lines.append("INSTRUMENT_SERIAL \"\(value(serial))\"")
        }
        let refresh = colorimeter.metadata["DISPLAY_TYPE_REFRESH"] ?? (["r": "YES", "n": "NO"][refresh])
        if let refresh, ["YES", "NO"].contains(refresh) { lines.append("DISPLAY_TYPE_REFRESH \"\(refresh)\"") }
        lines += ["NUMBER_OF_FIELDS 3", "BEGIN_DATA_FORMAT", "XYZ_X XYZ_Y XYZ_Z", "END_DATA_FORMAT",
                  "NUMBER_OF_SETS 3", "BEGIN_DATA"]
        lines += matrix.map { "\($0.x) \($0.y) \($0.z)" }
        return (lines + ["END_DATA", ""]).joined(separator: "\n")
    }

    public var validationCSV: String {
        let header = "R %,G %,B %,Reference status,Reference repeats,Colorimeter repeats,"
            + "\(referenceYCSVHeader),Reference Y SD (cd/m²),Raw Y (cd/m²),Raw Y SD (cd/m²),Corrected Y (cd/m²),"
            + "Raw Y minus reference (cd/m²),Corrected Y minus reference (cd/m²)," + chromaticityCSVHeaders
        let rows = validation.map { patch in
            let values: [Double?] = [patch.referencePhotometricY, patch.referenceYDeviation, patch.raw.y, patch.colorimeterYDeviation,
                                     patch.correctedPhotometricY, patch.raw.y - patch.referencePhotometricY,
                                     patch.correctedPhotometricY - patch.referencePhotometricY,
                                     patch.rawChromaticityError, patch.correctedChromaticityError]
            let stats = values.map { $0.map { String($0) } ?? "" }
            let rgb = [patch.rgb.x, patch.rgb.y, patch.rgb.z].map { String($0) }
            let status = patch.isBelowReferenceRange ? "Below reference range"
                : referenceMinimumY == nil ? "Reference limit unknown" : "Within reference range"
            let metadata = [status,
                            String(patch.referenceCount), String(patch.colorimeterCount)]
            return (rgb + metadata + stats).joined(separator: ",")
        }
        return ([header] + rows + [""]).joined(separator: "\n")
    }

    private static func apply(_ matrix: [SIMD3<Double>], to xyz: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(dot(matrix[0], xyz), dot(matrix[1], xyz), dot(matrix[2], xyz))
    }

    private static func average(_ values: [SIMD3<Double>]) -> SIMD3<Double> {
        values.reduce(.zero, +) / Double(values.count)
    }

    private static func deviation(_ values: [Double], mean: Double) -> Double? {
        guard values.count > 1 else { return nil }
        return sqrt(values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count - 1))
    }

    /// Solve the weighted least-squares problem with Householder QR, without squaring its condition number.
    private static func solve(target: [SIMD3<Double>], reference: [SIMD3<Double>]) throws -> [SIMD3<Double>] {
        var a = target
        var b = reference
        let scale = a.map { length($0) }.max() ?? 0
        for column in 0..<3 {
            try Task.checkCancellation()
            let rows = column..<a.count
            var v = rows.map { a[$0][column] }
            let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
            guard norm > scale * 1e-8 else {
                throw ArgumentError.invalid("The colorimeter’s patches do not span three independent color channels. Include separate red, green and blue.")
            }
            v[0] += v[0] >= 0 ? norm : -norm
            let factor = 2 / v.reduce(0) { $0 + $1 * $1 }
            var targetProjection = SIMD3<Double>.zero
            var referenceProjection = SIMD3<Double>.zero
            for (row, value) in zip(rows, v) {
                targetProjection += value * a[row]
                referenceProjection += value * b[row]
            }
            for (row, value) in zip(rows, v) {
                a[row] -= (factor * value) * targetProjection
                b[row] -= (factor * value) * referenceProjection
            }
        }
        var coefficients = Array(repeating: SIMD3<Double>.zero, count: 3)
        for row in (0..<3).reversed() {
            for column in (row + 1)..<3 { b[row] -= a[row][column] * coefficients[column] }
            coefficients[row] = b[row] / a[row][row]
        }
        return (0..<3).map { SIMD3(coefficients[0][$0], coefficients[1][$0], coefficients[2][$0]) }
    }
}
