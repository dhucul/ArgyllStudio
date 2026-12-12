import ArgyllCore
import Darwin
import Foundation

/// Maintains readings.json as a complete JSON array. Only the latest record can receive a late CCT.
struct SessionReadingArchive {
    private var pending: [WhiteReading] = []
    private var lastRecordOffset: UInt64?
    private var committedLength: UInt64?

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
        let handle = try FileHandle(forUpdating: temporary)
        var offset = lastRecordOffset ?? 1
        let newLength: UInt64
        do {
            if let committedLength {
                guard try handle.seekToEnd() == committedLength,
                      offset < committedLength else { throw CocoaError(.fileReadCorruptFile) }
                try handle.seek(toOffset: committedLength - 1)
                guard try handle.read(upToCount: 1) == Data("]".utf8) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            try handle.seek(toOffset: offset)
            let encoder = JSONEncoder()
            for (index, reading) in pending.enumerated() {
                if index > 0 { try handle.write(contentsOf: Data(",".utf8)) }
                offset = try handle.offset()
                try handle.write(contentsOf: encoder.encode(reading))
            }
            try handle.write(contentsOf: Data("]".utf8))
            newLength = try handle.offset()
            try handle.truncate(atOffset: newLength)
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
        committedLength = newLength
    }
}

/// Keep spectra.json a complete array and encode each committed record only once.
/// A clone or copy leaves the previous version intact if the append fails.
struct SpectraArchive {
    private var length: UInt64?

    mutating func append<T: Encodable>(_ sample: T, to url: URL) throws {
        let data = try JSONEncoder().encode(sample)
        let manager = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        if let length {
            if clonefile(url.path, temporary.path, 0) != 0 {
                try manager.copyItem(at: url, to: temporary)
            }
            let handle = try FileHandle(forUpdating: temporary)
            do {
                guard try handle.seekToEnd() == length else { throw CocoaError(.fileReadCorruptFile) }
                try handle.seek(toOffset: length - 1)
                guard try handle.read(upToCount: 1) == Data("]".utf8) else { throw CocoaError(.fileReadCorruptFile) }
                try handle.seek(toOffset: length - 1)
                try handle.write(contentsOf: Data(",".utf8))
                try handle.write(contentsOf: data)
                try handle.write(contentsOf: Data("]".utf8))
                let next = try handle.offset()
                try handle.close()
                _ = try manager.replaceItemAt(url, withItemAt: temporary)
                self.length = next
            } catch {
                try? handle.close()
                throw error
            }
        } else {
            let array = Data("[".utf8) + data + Data("]".utf8)
            try array.write(to: temporary)
            try manager.moveItem(at: temporary, to: url)
            length = UInt64(array.count)
        }
    }
}
