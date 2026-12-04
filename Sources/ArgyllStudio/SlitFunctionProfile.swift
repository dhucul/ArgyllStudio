import ArgyllCore
import Foundation

struct SlitFunctionProfile {
    let function: SlitFunction
    let name: String
    private let data: Data

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        self.function = try SlitFunction(data: data)
        self.name = url.lastPathComponent
        self.data = data
    }

    func archive(in directory: URL) throws {
        try data.write(to: Self.archiveURL(in: directory, mode: function.mode), options: .atomic)
    }

    func archiveBesideCorrections(in directory: URL) throws {
        try data.write(to: Self.correctionArchiveURL(in: directory, identifier: function.identifier), options: .atomic)
    }

    static func matching(_ identifier: String, in directory: URL, selected: Self?) -> Self? {
        guard SlitFunction.isIdentifier(identifier) else { return nil }
        let paths = [archiveURL(in: directory, mode: .emissive), correctionArchiveURL(in: directory, identifier: identifier)]
        let candidates = paths.compactMap { try? Self(url: $0) } + [selected].compactMap { $0 }
        return candidates.first {
            $0.function.mode == .emissive && $0.function.identifier == identifier
        }
    }

    private static func correctionArchiveURL(in directory: URL, identifier: String) -> URL {
        let filename = identifier.replacingOccurrences(of: ":", with: "-")
        return directory.appendingPathComponent("slit-function-\(filename).json")
    }

    private static func archiveURL(in directory: URL, mode: SlitFunction.Mode) -> URL {
        directory.appendingPathComponent(mode == .emissive ? "slit-function.json" : "slit-function-\(mode.rawValue).json")
    }
}
