import ArgyllCore
import Darwin
import Foundation

/// Maintains readings.json as a complete JSON array. Only the latest record can receive a late CCT.
struct SessionReadingArchive {
    private var pending: [WhiteReading] = []
    private var lastRecordOffset: UInt64?

    var latestReading: WhiteReading? { pending.last }

    mutating func record(_ reading: WhiteReading) {
        if pending.last?.id == reading.id {
            pending[pending.count - 1] = reading
        } else {
            pending.append(reading)
        }
    }

    mutating func save(to url: URL) throws {
        guard let latest = pending.last else { return }
        let manager = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }

        if lastRecordOffset != nil {
            // On APFS the unchanged prefix shares storage until the replacement is committed.
            if clonefile(url.path, temporary.path, 0) != 0 {
                try manager.copyItem(at: url, to: temporary)
            }
        } else {
            try Data("[".utf8).write(to: temporary)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        var offset = lastRecordOffset ?? 1
        do {
            try handle.seek(toOffset: offset)
            let encoder = JSONEncoder()
            for (index, reading) in pending.enumerated() {
                if index > 0 { try handle.write(contentsOf: Data(",".utf8)) }
                offset = try handle.offset()
                try handle.write(contentsOf: encoder.encode(reading))
            }
            try handle.write(contentsOf: Data("]".utf8))
            try handle.truncate(atOffset: handle.offset())
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        if lastRecordOffset == nil {
            try manager.moveItem(at: temporary, to: url)
        } else {
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        }
        pending = [latest]
        lastRecordOffset = offset
    }
}
