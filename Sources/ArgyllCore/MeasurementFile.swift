import Foundation

/// Size metadata on a reused URL can describe a previous version of the file.
package enum MeasurementFile {
    package static func read(_ source: URL, maximum: Int, label: String) throws -> Data {
        var url = source
        url.removeAllCachedResourceValues()
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ArgumentError.invalid("Choose a regular file for \(label).")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size > 0, size <= UInt64(maximum) else {
            throw ArgumentError.invalid("Choose a nonempty \(label) file of at most \(maximum) bytes.")
        }
        try file.seek(toOffset: 0)
        var data = Data()
        data.reserveCapacity(Int(size))
        while data.count <= Int(size) {
            let remaining = Int(size) + 1 - data.count
            guard let chunk = try file.read(upToCount: min(remaining, 65_536)), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard data.count == Int(size) else {
            throw ArgumentError.invalid("The \(label) file changed while reading. Try again.")
        }
        return data
    }
}
