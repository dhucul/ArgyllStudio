import Foundation

/// The single-table CGATS structure shared by observer and correction files.
struct CGATSTable {
    let signature: String
    let metadata: [String: String]
    let fields: [String]
    let samples: [String]

    init(text: String, signatures: Set<String>, context: String) throws {
        func invalid(_ message: String) -> ArgumentError { .invalid(context + ": " + message) }
        let clean = text.replacingOccurrences(of: "\u{feff}", with: "")
        let regex = try NSRegularExpression(pattern: #""[^"\r\n]*"|#[^\r\n]*|[^\s#]+"#)
        var tokens: [(value: String, quoted: Bool)] = []
        regex.enumerateMatches(in: clean, range: NSRange(clean.startIndex..., in: clean)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            guard let match, let range = Range(match.range, in: clean) else { return }
            let value = String(clean[range])
            guard !value.hasPrefix("#") else { return }
            tokens.append((value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")), value.hasPrefix("\"")))
        }
        try Task.checkCancellation()
        guard let first = tokens.first, signatures.contains(first.value), !first.quoted else {
            throw invalid("expected a \(signatures.sorted().joined(separator: " or ")) file.")
        }
        enum Section { case metadata, format, data, finished }
        var section = Section.metadata, formatSeen = false
        var metadata: [String: String] = [:], fields: [String] = [], samples: [String] = []
        var index = 1
        while index < tokens.count {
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
                    guard !token.quoted, index + 1 < tokens.count else { throw invalid("incomplete metadata entry.") }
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
                if !token.quoted, token.value == "END_DATA" { section = .finished }
                else { samples.append(token.value) }
                index += 1
            case .finished:
                throw invalid("extra data after the table.")
            }
        }
        guard case .finished = section else { throw invalid("the data sections are incomplete.") }
        self.signature = first.value; self.metadata = metadata; self.fields = fields; self.samples = samples
    }
}
