import Foundation
import simd

public struct MonitorMeasurements {
    enum PatchRole: String {
        case fit = "FIT", shadow = "SHADOW", check = "VALIDATION"
        static let field = "PATCH_ROLE"
    }

    public let instrument: String
    let metadata: [String: String]
    let readings: [SIMD3<Double>: [SIMD3<Double>]]
    let roles: [SIMD3<Double>: PatchRole]?

    public init(url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, (1...16_777_216).contains(info.fileSize ?? 0) else {
            throw ArgumentError.invalid("Choose a display measurement file smaller than 16 MB.")
        }
        try self.init(text: String(contentsOf: url, encoding: .utf8))
    }

    public init(text: String) throws {
        let table = try CGATSTable(text: text, signatures: ["CTI3"], context: "Monitor measurements")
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
            guard white.count == 3, let y = Double(white[1]), y.isFinite, y > 0 else {
                throw ArgumentError.invalid("Normalized .ti3 readings need the measured white luminance to recover absolute XYZ.")
            }
            scale = y / 100
        default: throw ArgumentError.invalid("The .ti3 file has an invalid NORMALIZED_TO_Y_100 value.")
        }
        let roleColumn = table.fields.firstIndex(of: PatchRole.field)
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
        self.readings = patches
        self.roles = roleColumn == nil ? nil : roles
    }
}

public struct MonitorCorrelation {
    public struct PatchResult {
        public let rgb: SIMD3<Double>
        public let reference: SIMD3<Double>
        public let raw: SIMD3<Double>
        public let corrected: SIMD3<Double>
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
    public let patches: [PatchResult]
    public let referenceMinimumY: Double?
    public let fitPatchCount: Int
    public var validation: [PatchResult] { patches.filter(\.isNearBlackValidation) }
    public var validationCount: Int { validation.filter { !$0.isBelowReferenceRange }.count }
    public var nearBlackLuminanceError: (raw: Double, corrected: Double)? {
        let eligible = validation.filter { !$0.isBelowReferenceRange }
        guard !eligible.isEmpty else { return nil }
        let totals = eligible.reduce(SIMD2<Double>.zero) { sum, patch in
            sum + SIMD2(abs(patch.raw.y - patch.reference.y), abs(patch.corrected.y - patch.reference.y))
        } / Double(eligible.count)
        return (totals.x, totals.y)
    }
    public var nearBlackChromaticityError: (raw: Double, corrected: Double)? {
        let errors = validation.compactMap { patch -> SIMD2<Double>? in
            guard let raw = patch.rawChromaticityError, let corrected = patch.correctedChromaticityError else { return nil }
            return SIMD2(raw, corrected)
        }
        guard !errors.isEmpty else { return nil }
        let means = errors.reduce(.zero, +) / Double(errors.count)
        return (means.x, means.y)
    }

    public init(reference: MonitorMeasurements, colorimeter: MonitorMeasurements) throws {
        for key in ["DISPLAY_UUID", "DISPLAY_PRESET_ID"] {
            if let a = reference.metadata[key], let b = colorimeter.metadata[key], a != b {
                throw ArgumentError.invalid("Both charts must come from the same physical display and preset.")
            }
        }
        let patchKeyword = NativePatchProtocol.chartKeyword
        guard reference.metadata[patchKeyword] == colorimeter.metadata[patchKeyword] else {
            throw ArgumentError.invalid("Both charts must use the same patch size, surround, and settling protocol. Capture a matched pair of charts.")
        }
        let observers = CorrectionDocument.declaredObservers(in: reference.metadata)
            + CorrectionDocument.declaredObservers(in: colorimeter.metadata)
        guard observers.allSatisfy(CorrectionDocument.isStandardObserver) else {
            throw ArgumentError.invalid("Native correlation needs CIE 1931 2° XYZ from both meters.")
        }
        guard reference.metadata["INSTRUMENT_TYPE_SPECTRAL"] != "NO",
              colorimeter.metadata["INSTRUMENT_TYPE_SPECTRAL"] != "YES", reference.instrument != colorimeter.instrument else {
            throw ArgumentError.invalid("Use spectrometer readings as the reference and separate, uncorrected colorimeter readings as the target.")
        }
        guard Set(reference.readings.keys) == Set(colorimeter.readings.keys) else {
            throw ArgumentError.invalid("The meters must measure the same RGB patches. Compare the two patch charts and display modes.")
        }
        guard reference.roles == colorimeter.roles else {
            throw ArgumentError.invalid("The two .ti3 files must give matching roles to the same RGB patches.")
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
            return (rgb: rgb, reference: Self.average(referenceValues), raw: Self.average(rawValues),
                    refValues: referenceValues, rawValues: rawValues,
                    holdout: rgb.x == rgb.y && rgb.y == rgb.z && rgb.x <= 10,
                    belowRange: referenceValues.contains { $0.y < (minimumY ?? 0) })
        }
        let fit = pairs.filter {
            (reference.roles?[$0.rgb] ?? .fit) == .fit && !$0.holdout && !$0.belowRange && $0.reference.y > 0
        }
        guard fit.count >= 3, let maxY = fit.map(\.reference.y).max() else {
            throw ArgumentError.invalid("Measure independent red, green and blue patches above the meter’s low-light limit.")
        }
        // Balance dim and bright patches without allowing a noisy near-zero reading to dominate.
        let weights = fit.map { sqrt(maxY / max($0.reference.y, 0.05 * maxY)) }
        let matrix = try Self.solve(target: zip(fit.map(\.raw), weights).map(*),
                                    reference: zip(fit.map(\.reference), weights).map(*))
        self.matrix = matrix
        self.referenceMinimumY = minimumY
        self.fitPatchCount = fit.count
        self.patches = pairs.map { pair in
            let corrected = Self.apply(matrix, to: pair.raw)
            return PatchResult(rgb: pair.rgb, reference: pair.reference, raw: pair.raw, corrected: corrected,
                               referenceCount: pair.refValues.count, colorimeterCount: pair.rawValues.count,
                               referenceYDeviation: Self.deviation(pair.refValues, mean: pair.reference.y),
                               colorimeterYDeviation: Self.deviation(pair.rawValues, mean: pair.raw.y),
                               isNearBlackValidation: pair.holdout, isBelowReferenceRange: pair.belowRange,
                               rawChromaticityError: pair.belowRange ? nil : Self.chromaticityError(pair.raw, pair.reference),
                               correctedChromaticityError: pair.belowRange ? nil : Self.chromaticityError(corrected, pair.reference))
        }
    }

    public func corrected(_ xyz: SIMD3<Double>) -> SIMD3<Double> { Self.apply(matrix, to: xyz) }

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
                     "KEYWORD \"OBSERVER\"", "OBSERVER \"1931_2\"", "COLOR_REP \"XYZ\""]
        let key = ColorimeterMeasurementEngine.keyword
        let engine = ColorimeterMeasurementEngine.recorded(in: colorimeter.metadata)
        lines += ["KEYWORD \"\(key)\"", "\(key) \"\(engine.rawValue)\""]
        if !technology.isEmpty { lines.append("TECHNOLOGY \"\(value(technology))\"") }
        let gridKey = NativeCorrelationChart.referenceGridKeyword
        if let rawGrid = reference.metadata[gridKey], let grid = NativeSpectralGrid(rawValue: rawGrid) {
            lines += ["KEYWORD \"\(gridKey)\"", "\(gridKey) \"\(grid.rawValue)\""]
        }
        let slitKey = SlitFunction.keyword
        if let slit = reference.metadata[slitKey] {
            guard reference.metadata[gridKey] == NativeSpectralGrid.fine.rawValue, SlitFunction.isIdentifier(slit) else {
                throw ArgumentError.invalid("The reference chart contains invalid slit-function metadata.")
            }
            lines += ["KEYWORD \"\(slitKey)\"", "\(slitKey) \"\(slit)\""]
        }
        for key in ["DISPLAY_UUID", "DISPLAY_PRESET_ID", NativePatchProtocol.chartKeyword] {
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
        let header = "R %,G %,B %,Reference status,Reference repeats,Colorimeter repeats,Reference Y,Reference Y SD,Raw Y,Raw Y SD,Corrected Y,Raw Y minus reference,Corrected Y minus reference,Raw delta u'v',Corrected delta u'v'"
        let rows = validation.map { patch in
            let values: [Double?] = [patch.reference.y, patch.referenceYDeviation, patch.raw.y, patch.colorimeterYDeviation,
                                     patch.corrected.y, patch.raw.y - patch.reference.y, patch.corrected.y - patch.reference.y,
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

    private static func deviation(_ values: [SIMD3<Double>], mean: Double) -> Double? {
        guard values.count > 1 else { return nil }
        return sqrt(values.reduce(0) { $0 + pow($1.y - mean, 2) } / Double(values.count - 1))
    }

    private static func chromaticityError(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double? {
        func uv(_ xyz: SIMD3<Double>) -> SIMD2<Double>? {
            let denominator = xyz.x + 15 * xyz.y + 3 * xyz.z
            guard xyz.y > 0, denominator > 0 else { return nil }
            return SIMD2(4 * xyz.x, 9 * xyz.y) / denominator
        }
        guard let a = uv(a), let b = uv(b) else { return nil }
        return distance(a, b)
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
