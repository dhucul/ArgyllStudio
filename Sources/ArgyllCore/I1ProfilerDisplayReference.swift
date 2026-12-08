import Foundation

public struct I1ProfilerDisplayReference: Sendable {
    public let patches: [MonitorPatchReading]
    private let mainPatchCount: Int

    public init(data: Data) throws {
        guard data.count <= 16 * 1024 * 1024 else {
            throw ArgumentError.invalid("The i1Profiler measurement file is too large.")
        }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        let reader = DisplayReferenceXML()
        parser.delegate = reader
        guard parser.parse(), !reader.invalid, !reader.pairs.isEmpty,
              reader.pairs.values.allSatisfy({ $0.rgb != nil && $0.xyz != nil }) else {
            throw ArgumentError.invalid("Choose an i1Profiler Display Measurements (.dmxf) file with matched RGB and XYZ patches.")
        }
        let keys = reader.pairs.keys.sorted()
        mainPatchCount = keys.prefix { !$0.hasPrefix("opt") }.count
        patches = keys.compactMap {
            guard let pair = reader.pairs[$0], let rgb = pair.rgb, let xyz = pair.xyz else { return nil }
            return MonitorPatchReading(rgb: rgb / 255, xyz: xyz)
        }
    }

    public struct Comparison: Identifiable, Sendable {
        public let id: Int
        public let measured: MonitorPatchReading
        public let reference: MonitorPatchReading
        public var luminanceDifference: Double { measured.xyz.y - reference.xyz.y }
        public let chromaticityDifference: Double?
    }

    public func compare(_ readings: [MonitorPatchReading], luminanceRange: ClosedRange<Double>? = nil) -> [Comparison] {
        readings.enumerated().compactMap { index, reading in
            guard reading.xyz.allFinite, reading.rgb.allFinite else { return nil }
            // A .dmxf target is specified in 8-bit codes. Prefer the closest target,
            // and skip a tie between different targets rather than pairing by file order.
            let candidates = patches.enumerated().compactMap { position, patch -> (distance: Double, patch: MonitorPatchReading, isMain: Bool)? in
                let difference = patch.rgb - reading.rgb
                let delta = SIMD3(abs(difference.x), abs(difference.y), abs(difference.z))
                return delta.max() <= 0.5 / 255 + 1e-10 ? (delta.x + delta.y + delta.z, patch, position < mainPatchCount) : nil
            }.sorted { $0.distance < $1.distance }
            guard let closest = candidates.first else { return nil }
            let matches = candidates.prefix { abs($0.distance - closest.distance) < 1e-10 }
            guard matches.allSatisfy({ $0.patch.rgb == closest.patch.rgb }) else { return nil }
            // Optimization targets belong to a different measurement pass.
            let mainMatches = matches.filter { $0.isMain }
            let matchedPatches = mainMatches.isEmpty ? Array(matches) : mainMatches
            let average = matchedPatches.reduce(SIMD3<Double>.zero) { $0 + $1.patch.xyz } / Double(matchedPatches.count)
            let reference = MonitorPatchReading(rgb: closest.patch.rgb, xyz: average)
            var difference: Double?
            if luminanceRange?.contains(reading.xyz.y) != false, luminanceRange?.contains(average.y) != false,
               let xy = Chromaticity.xy(reading.xyz), let referenceXY = Chromaticity.xy(average) {
                difference = Chromaticity.deltaUVPrime(xy, referenceXY)
            }
            return Comparison(id: index, measured: reading, reference: reference, chromaticityDifference: difference)
        }
    }
}

private final class DisplayReferenceXML: NSObject, XMLParserDelegate {
    struct Pair {
        var rgb: SIMD3<Double>?
        var xyz: SIMD3<Double>?
    }

    private let namespace = "http://colorexchangeformat.com/CxF3-core"
    private let types: [String: (prefix: String, fields: [String], isRGB: Bool)] = [
        "Target": ("", ["R", "G", "B"], true),
        "Measurement": ("", ["X", "Y", "Z"], false),
        "OptTarget": ("opt", ["R", "G", "B"], true),
        "OptMeasurement": ("opt", ["X", "Y", "Z"], false)
    ]
    private var path: [String] = []
    private var object: (key: String, fields: [String], isRGB: Bool)?
    private var values: [String: Double] = [:]
    private var contents = ""
    private(set) var pairs: [String: Pair] = [:]
    private(set) var invalid = false

    private var inColor: Bool {
        guard path.count == 7, let object else { return false }
        return path[4] == (object.isRGB ? "DeviceColorValues" : "ColorValues")
            && path[5] == (object.isRGB ? "ColorRGB" : "ColorCIEXYZ")
            && object.fields.contains(path[6])
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        path.append(namespaceURI == namespace ? element : "")
        if path.count > 64 { invalid = true; parser.abortParsing(); return }
        guard path == ["CxF", "Resources", "ObjectCollection", "Object"],
              let name = attributes["Name"], let type = attributes["ObjectType"], let format = types[type] else { return }
        let suffix = name.dropFirst(type.count)
        guard name.hasPrefix(type), let number = Int(suffix), number > 0 else {
            invalid = true; parser.abortParsing(); return
        }
        object = (format.prefix + String(number), format.fields, format.isRGB)
        values = [:]
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inColor {
            contents += string
            if contents.count > 128 { invalid = true; parser.abortParsing() }
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        defer { path.removeLast() }
        if inColor {
            defer { contents = "" }
            guard values[element] == nil, let value = Double(contents.trimmingCharacters(in: .whitespacesAndNewlines)),
                  value.isFinite else { invalid = true; parser.abortParsing(); return }
            values[element] = value
        }
        guard path.count == 4, let object else { return }
        defer { self.object = nil }
        let components = object.fields.compactMap { values[$0] }
        guard components.count == 3 else { invalid = true; parser.abortParsing(); return }
        let color = SIMD3(components[0], components[1], components[2])
        var pair = pairs[object.key, default: Pair()]
        if object.isRGB {
            guard pair.rgb == nil, components.allSatisfy({ (0...255).contains($0) }) else {
                invalid = true; parser.abortParsing(); return
            }
            pair.rgb = color
        } else {
            guard pair.xyz == nil else { invalid = true; parser.abortParsing(); return }
            pair.xyz = color
        }
        pairs[object.key] = pair
    }
}
