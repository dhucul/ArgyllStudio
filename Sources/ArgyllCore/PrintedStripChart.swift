import Foundation

public enum PrintedStripChart {
    @discardableResult
    public static func validateLayout(at url: URL) throws -> Int {
        try layoutIDs(at: url).count
    }

    private static func layoutIDs(at url: URL) throws -> Set<String> {
        let table = try readTable(at: url, signature: "CTI2", context: "Chart layout", maximum: 8_388_608)
        guard let steps = table.metadata["STEPS_IN_PASS"].flatMap(Int.init), steps > 1,
              table.metadata["PASSES_IN_STRIPS2"] != nil || table.metadata["PASSES_IN_STRIPS"] != nil,
              let locations = table.fields.firstIndex(of: "SAMPLE_LOC"),
              let sampleIDs = table.fields.firstIndex(of: "SAMPLE_ID"),
              let count = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), count >= steps,
              table.samples.count % table.fields.count == 0,
              count == table.samples.count / table.fields.count else {
            throw ArgumentError.invalid("Choose a .ti2 layout with multi-patch strips prepared for the i1Pro 3 Plus.")
        }
        // Modern printtarg emits comma-separated pass counts, including any padded slots.
        if let raw = table.metadata["PASSES_IN_STRIPS2"] {
            var remaining = count / steps
            for part in raw.split(separator: ",", omittingEmptySubsequences: false) {
                guard let passes = Int(part.trimmingCharacters(in: .whitespaces)), passes > 0, passes <= remaining else {
                    throw ArgumentError.invalid("The chart has an invalid strip pass count.")
                }
                remaining -= passes
            }
            guard remaining == 0, count % steps == 0 else {
                throw ArgumentError.invalid("The strip dimensions do not match the number of patch positions.")
            }
        } else if table.metadata["PASSES_IN_STRIPS"]?.trimmingCharacters(in: .whitespaces).isEmpty != false {
            throw ArgumentError.invalid("The chart has no strip pass information.")
        }
        let positions = stride(from: locations, to: table.samples.count, by: table.fields.count).map { table.samples[$0] }
        guard !positions.contains(""), Set(positions).count == positions.count else {
            throw ArgumentError.invalid("The chart layout has missing or duplicate patch positions.")
        }
        // printtarg pads incomplete strips with sample 0. chartread leaves
        // those positions out of the measured patch table.
        let ids = stride(from: sampleIDs, to: table.samples.count, by: table.fields.count)
            .map { table.samples[$0] }.filter { $0 != "0" }
        guard !ids.isEmpty else {
            throw ArgumentError.invalid("The chart layout has no measurable patches.")
        }
        let unique = Set(ids)
        guard !unique.contains(""), unique.count == ids.count else {
            throw ArgumentError.invalid("The chart layout has missing or duplicate sample IDs.")
        }
        return unique
    }

    public static func measuredPatchCount(at url: URL, layout: URL? = nil) throws -> Int {
        try measuredIDs(at: url, layout: layout).count
    }

    public static func measuredIDs(at url: URL, layout: URL? = nil) throws -> Set<String> {
        let table = try readTable(at: url, signature: "CTI3", context: "Strip measurements")
        guard table.metadata["NUMBER_OF_FIELDS"].flatMap(Int.init) == table.fields.count,
              let count = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), count > 0,
              let idColumn = table.fields.firstIndex(of: "SAMPLE_ID"),
              let x = table.fields.firstIndex(of: "XYZ_X"), let y = table.fields.firstIndex(of: "XYZ_Y"),
              let z = table.fields.firstIndex(of: "XYZ_Z"),
              table.samples.count % table.fields.count == 0, count == table.samples.count / table.fields.count else {
            throw ArgumentError.invalid("The strip scan did not save any complete XYZ patches.")
        }
        let expected = try layout.map { try layoutIDs(at: $0) }
        var seen = Set<String>()
        for offset in stride(from: 0, to: table.samples.count, by: table.fields.count) {
            let id = table.samples[offset + idColumn]
            guard !id.isEmpty, id != "0", seen.insert(id).inserted, expected?.contains(id) != false else {
                throw ArgumentError.invalid("The strip measurements contain a missing, duplicate or unexpected sample ID.")
            }
            guard [x, y, z].allSatisfy({ Double(table.samples[offset + $0])?.isFinite == true }) else {
                throw ArgumentError.invalid("Strip sample \(id) has invalid XYZ measurements.")
            }
        }
        return seen
    }

    private static func readTable(at url: URL, signature: String, context: String,
                                  maximum: Int? = nil) throws -> CGATSTable {
        let text: String
        if let maximum {
            let data = try MeasurementFile.read(url, maximum: maximum, label: context)
            guard let decoded = String(data: data, encoding: .utf8) else {
                throw ArgumentError.invalid("Chart layout must be UTF-8 text.")
            }
            text = decoded
        } else {
            text = try String(contentsOf: url, encoding: .utf8)
        }
        // Argyll may append a CAL table after the chart's primary table.
        guard let end = text.range(of: #"(?m)^[ \t]*END_DATA[ \t]*(?:#[^\r\n]*)?(?=\r?$)"#, options: .regularExpression) else {
            throw ArgumentError.invalid("\(context) has an incomplete data table.")
        }
        let table = try CGATSTable(text: String(text[..<end.upperBound]), signatures: [signature], context: context)
        guard table.metadata["NUMBER_OF_FIELDS"].map({ Int($0) == table.fields.count }) != false,
              Set(table.fields).count == table.fields.count else {
            throw ArgumentError.invalid("\(context) has an invalid data format.")
        }
        return table
    }

    public static func meterPort(in help: String) throws -> Int {
        let ports = help.split(whereSeparator: \.isNewline).compactMap {
            TextMatch.first(#"^\s*(\d+)\s*=.*\bX-Rite i1 Pro 3\b"#, in: String($0)).flatMap(Int.init)
        }
        guard let port = ports.first else {
            throw ArgumentError.invalid("ArgyllCMS did not find an i1Pro 3 Plus. Connect it, close other meter software, and try again.")
        }
        guard ports.count == 1 else {
            throw ArgumentError.invalid("Connect only the i1Pro 3 Plus you want to scan with, then try again.")
        }
        return port
    }

    public static func scan(port: Int, condition: ReflectiveCondition, resume: Bool = false) -> Command {
        let filter: String
        switch condition {
        case .m0: filter = "n"
        case .m1: filter = "5"
        case .m2: filter = "u"
        case .m3: filter = "p"
        }
        var arguments = ["-v", "-c", String(port), "-F", filter]
        if resume { arguments.append("-r") }
        arguments.append("strip")
        return Command(.chartread, arguments,
                       title: "Scan printed chart strips", expectedFiles: ["strip.ti3"])
    }
}
