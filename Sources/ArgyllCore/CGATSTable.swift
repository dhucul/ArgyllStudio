import Foundation

/// The single-table CGATS structure shared by observer and correction files.
struct CGATSTable {
    let signature: String
    let metadata: [String: String]
    let fields: [String]
    let samples: [String]

    private typealias Token = (value: String, quoted: Bool, newLine: Bool)

    init(text: String, signatures: Set<String>, context: String, allowsCalibration: Bool = false) throws {
        let clean = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        let regex = try NSRegularExpression(pattern: #""[^"\r\n]*"|#[^\r\n]*|[\r\n]+|[^\s#]+"#)
        var tokens: [Token] = []
        var malformedQuote = false, newLine = false
        regex.enumerateMatches(in: clean, range: NSRange(clean.startIndex..., in: clean)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            guard let match, let range = Range(match.range, in: clean) else { return }
            let value = String(clean[range])
            if value.first?.isNewline == true { newLine = true; return }
            guard !value.hasPrefix("#") else { return }
            defer { newLine = false }
            if value.hasPrefix("\"") {
                guard value.count >= 2, value.hasSuffix("\""),
                      range.upperBound == clean.endIndex || clean[range.upperBound].isWhitespace || clean[range.upperBound] == "#" else {
                    malformedQuote = true
                    stop.pointee = true
                    return
                }
                tokens.append((String(value.dropFirst().dropLast()), true, newLine))
            } else {
                guard !value.contains("\"") else {
                    malformedQuote = true
                    stop.pointee = true
                    return
                }
                tokens.append((value, false, newLine))
            }
        }
        try Task.checkCancellation()
        guard !malformedQuote else { throw ArgumentError.invalid(context + ": malformed quoted field.") }
        var remaining = tokens[...]
        self = try Self.parse(&remaining, signatures: signatures, context: context)
        if allowsCalibration, !remaining.isEmpty {
            let calibration = try Self.parse(&remaining, signatures: ["CAL"], context: "Appended calibration")
            try CommandResults.validateCalibration(calibration)
        }
        guard remaining.isEmpty else { throw ArgumentError.invalid(context + ": extra data after the table.") }
    }

    private init(signature: String, metadata: [String: String], fields: [String], samples: [String]) {
        self.signature = signature
        self.metadata = metadata
        self.fields = fields
        self.samples = samples
    }

    private static func parse(_ tokens: inout ArraySlice<Token>, signatures: Set<String>, context: String) throws -> Self {
        func invalid(_ message: String) -> ArgumentError { .invalid(context + ": " + message) }
        guard let first = tokens.first, signatures.contains(first.value), !first.quoted else {
            throw invalid("expected a \(signatures.sorted().joined(separator: " or ")) file.")
        }
        enum Section { case metadata, format, data }
        var section = Section.metadata, formatSeen = false
        var metadata: [String: String] = [:], fields: [String] = [], samples: [String] = []
        var index = tokens.startIndex + 1, rowWidth = 0
        while index < tokens.endIndex {
            try Task.checkCancellation()
            let token = tokens[index]
            switch section {
            case .metadata:
                if !token.quoted, token.value == "BEGIN_DATA_FORMAT" {
                    guard !formatSeen else { throw invalid("only one data table is supported.") }
                    formatSeen = true; section = .format; index += 1
                } else if !token.quoted, token.value == "BEGIN_DATA" {
                    guard formatSeen else { throw invalid("the data format must precede the samples.") }
                    section = .data; index += 1
                } else {
                    guard !token.quoted, index + 1 < tokens.endIndex else { throw invalid("incomplete metadata entry.") }
                    // Declarations do not supply values. Quoted values are never markers.
                    if token.value != "KEYWORD" {
                        guard metadata[token.value] == nil else { throw invalid("duplicate metadata entry \(token.value).") }
                        metadata[token.value] = tokens[index + 1].value
                    }
                    index += 2
                }
            case .format:
                if !token.quoted, token.value == "END_DATA_FORMAT" { section = .metadata }
                else { fields.append(token.value) }
                index += 1
            case .data:
                let isEnd = !token.quoted && token.value == "END_DATA"
                if (token.newLine || isEnd) && rowWidth > 0 {
                    guard rowWidth == fields.count else { throw invalid("A data row does not match the field count.") }
                    rowWidth = 0
                }
                if isEnd {
                    tokens = tokens[(index + 1)...]
                    return Self(signature: first.value, metadata: metadata, fields: fields, samples: samples)
                }
                rowWidth += 1
                samples.append(token.value)
                index += 1
            }
        }
        throw invalid("the data sections are incomplete.")
    }
}
