import Foundation

public struct I1ProfilerDisplayReference: Sendable {
    public let patches: [MonitorPatchReading]
    private typealias Bucket = SIMD3<Int>
    private let lookup: [Bucket: [MonitorPatchReading]]

    private static func bucket(_ rgb: SIMD3<Double>) -> Bucket {
        Bucket(Int(floor(rgb.x * 255)), Int(floor(rgb.y * 255)), Int(floor(rgb.z * 255)))
    }

    // Group exact targets once. Main measurements take precedence over optimization passes.
    private struct Average {
        var xyz = SIMD3<Double>.zero
        var count = 0
        mutating func add(_ sample: SIMD3<Double>) {
            count += 1
            let n = Double(count)
            for i in 0..<3 {
                let delta = sample[i] - xyz[i]
                // Opposite signs can overflow even though the mean is representable.
                if delta.isFinite { xyz[i] += delta / n }
                else { xyz[i] = xyz[i] * ((n - 1) / n) + sample[i] / n }
            }
        }
    }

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
        let mainPatchCount = keys.prefix { !$0.hasPrefix("opt") }.count
        patches = keys.compactMap {
            guard let pair = reader.pairs[$0], let rgb = pair.rgb, let xyz = pair.xyz else { return nil }
            return MonitorPatchReading(rgb: rgb / 255, xyz: xyz)
        }
        var means: [SIMD3<Double>: Average] = [:]
        let main = Set(patches.prefix(mainPatchCount).map(\.rgb))
        for (index, patch) in patches.enumerated() where index < mainPatchCount || !main.contains(patch.rgb) {
            means[patch.rgb, default: Average()].add(patch.xyz)
        }
        var buckets: [Bucket: [MonitorPatchReading]] = [:]
        for (rgb, mean) in means {
            guard mean.xyz.allFinite else { throw ArgumentError.invalid("Invalid mean XYZ.") }
            buckets[Self.bucket(rgb), default: []].append(MonitorPatchReading(rgb: rgb, xyz: mean.xyz))
        }
        lookup = buckets
    }

    private func closest(to rgb: SIMD3<Double>) -> MonitorPatchReading? {
        let radius = 0.5 / 255 + 1e-10
        guard rgb.allFinite, rgb.min() >= -radius, rgb.max() <= 1 + radius else { return nil }
        let center = Self.bucket(rgb)
        var best: MonitorPatchReading?
        var first = Double.infinity, second = Double.infinity
        // Fractional codes near a boundary can fall in either neighboring bucket.
        for x in (center.x - 1)...(center.x + 1) {
            for y in (center.y - 1)...(center.y + 1) {
                for z in (center.z - 1)...(center.z + 1) {
                    guard let candidates = lookup[Bucket(x, y, z)] else { continue }
                    for patch in candidates {
                        let d = patch.rgb - rgb
                        let delta = SIMD3(abs(d.x), abs(d.y), abs(d.z))
                        guard delta.max() <= radius else { continue }
                        let distance = delta.x + delta.y + delta.z
                        if distance < first {
                            second = first
                            first = distance
                            best = patch
                        } else { second = min(second, distance) }
                    }
                }
            }
        }
        return second - first < 1e-10 ? nil : best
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
            guard reading.xyz.allFinite, let reference = closest(to: reading.rgb),
                  (reading.xyz.y - reference.xyz.y).isFinite else { return nil }
            let average = reference.xyz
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
    private var foundVector = false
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
        // A component is a scalar. Do not concatenate text around child elements.
        if inColor { invalid = true; parser.abortParsing(); return }
        path.append(namespaceURI == namespace ? element : "")
        if path.count > 64 { invalid = true; parser.abortParsing(); return }
        if path.count == 6, let object,
           path[4] == (object.isRGB ? "DeviceColorValues" : "ColorValues"),
           path[5] == (object.isRGB ? "ColorRGB" : "ColorCIEXYZ") {
            // Components must belong to a single vector, even in a partial export.
            guard !foundVector else { invalid = true; parser.abortParsing(); return }
            foundVector = true
        }
        guard path == ["CxF", "Resources", "ObjectCollection", "Object"],
              let type = attributes["ObjectType"], let format = types[type] else { return }
        guard let name = attributes["Name"] else { invalid = true; parser.abortParsing(); return }
        let suffix = name.dropFirst(type.count)
        guard name.hasPrefix(type), let number = Int(suffix), number > 0 else {
            invalid = true; parser.abortParsing(); return
        }
        object = (format.prefix + String(number), format.fields, format.isRGB)
        foundVector = false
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
