import Foundation

struct ProfileFile: Identifiable {
    var id: String { url.path }
    let url: URL
    let date: Date
    let size: Int

    /// Traverse incrementally, keeping only regular ICC files and checking for a newer scan.
    static func discover(in root: URL, imported: [URL]) throws -> [ProfileFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        var unique: [String: ProfileFile] = [:]
        func consider(_ item: URL) throws {
            try Task.checkCancellation()
            guard ["icc", "icm"].contains(item.pathExtension.lowercased()) else { return }
            let url = item.standardizedFileURL
            guard unique[url.path] == nil, let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return }
            unique[url.path] = ProfileFile(url: url, date: values.contentModificationDate ?? .distantPast,
                                           size: values.fileSize ?? 0)
        }

        if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                       options: [.skipsHiddenFiles]) {
            for case let item as URL in files { try consider(item) }
        }
        for item in imported { try consider(item) }
        try Task.checkCancellation()
        return unique.values.sorted { $0.date == $1.date ? $0.url.path < $1.url.path : $0.date > $1.date }
    }
}
