import Foundation

public enum PrintedStripChart {
    @discardableResult
    public static func validateLayout(at url: URL) throws -> Int {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...8_388_608).contains(size) else {
            throw ArgumentError.invalid("Choose a nonempty chart layout (.ti2) up to 8 MB.")
        }
        let table = try readTable(at: url, signature: "CTI2", context: "Chart layout")
        guard let steps = table.metadata["STEPS_IN_PASS"].flatMap(Int.init), steps > 1,
              table.metadata["PASSES_IN_STRIPS2"] != nil || table.metadata["PASSES_IN_STRIPS"] != nil,
              let locations = table.fields.firstIndex(of: "SAMPLE_LOC"),
              let sampleIDs = table.fields.firstIndex(of: "SAMPLE_ID"),
              let count = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), count >= steps,
              table.samples.count % table.fields.count == 0,
              count == table.samples.count / table.fields.count else {
            throw ArgumentError.invalid("Choose a .ti2 layout with multi-patch strips prepared for the i1Pro 3 Plus.")
        }
        let positions = stride(from: locations, to: table.samples.count, by: table.fields.count).map { table.samples[$0] }
        guard !positions.contains(""), Set(positions).count == positions.count else {
            throw ArgumentError.invalid("The chart layout has missing or duplicate patch positions.")
        }
        // printtarg pads incomplete strips with sample 0. chartread leaves
        // those positions out of the measured patch table.
        let patchCount = stride(from: sampleIDs, to: table.samples.count, by: table.fields.count)
            .filter { table.samples[$0] != "0" }.count
        guard patchCount > 0 else {
            throw ArgumentError.invalid("The chart layout has no measurable patches.")
        }
        return patchCount
    }

    public static func measuredPatchCount(at url: URL) throws -> Int {
        let table = try readTable(at: url, signature: "CTI3", context: "Strip measurements")
        guard let count = table.metadata["NUMBER_OF_SETS"].flatMap(Int.init), count > 0,
              ["SAMPLE_ID", "XYZ_X", "XYZ_Y", "XYZ_Z"].allSatisfy(table.fields.contains),
              table.samples.count % table.fields.count == 0, count == table.samples.count / table.fields.count else {
            throw ArgumentError.invalid("The strip scan did not save any complete XYZ patches.")
        }
        return count
    }

    private static func readTable(at url: URL, signature: String, context: String) throws -> CGATSTable {
        let text = try String(contentsOf: url, encoding: .utf8)
        // Argyll may append a CAL table after the chart's primary table.
        guard let end = text.range(of: #"(?m)^END_DATA[ \t]*(?=\r?$)"#, options: .regularExpression) else {
            throw ArgumentError.invalid("\(context) has an incomplete data table.")
        }
        return try CGATSTable(text: String(text[..<end.upperBound]), signatures: [signature], context: context)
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
