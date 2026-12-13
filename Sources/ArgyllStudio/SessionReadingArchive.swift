import ArgyllCore
import CryptoKit
import Darwin
import Foundation

/// Maintains readings.json as a complete JSON array. Only the latest record can receive a late CCT.
struct SessionReadingArchive {
    private var pending: [WhiteReading] = []
    private var archive = JSONArchive()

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
        try archive.save(pending, to: url, replaceLast: true)
        pending = [latest]
    }
}

/// Keep spectra.json a complete array and encode each committed record only once.
struct SpectraArchive {
    private var archive = JSONArchive()

    mutating func append<T: Encodable>(_ sample: T, to url: URL) throws {
        try archive.save([sample], to: url, replaceLast: false)
    }
}

private struct JSONArchive {
    // Keep the hash state at the next write offset, before the replaceable reading
    // (if any) and closing bracket. A failed save must leave both checkpoints intact.
    private var offset: UInt64 = 0
    private var prefix = SHA256()
    private var digest: SHA256.Digest?
    private var stamp: FileStamp?

    mutating func save<T: Encodable>(_ records: [T], to url: URL, replaceLast: Bool) throws {
        guard !records.isEmpty else { return }
        let manager = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }

        let source = digest == nil ? nil : try FileStamp(url)
        if let source {
            if let stamp, source.size != stamp.size { throw CocoaError(.fileReadCorruptFile) }
            // On APFS the unchanged prefix shares storage until the replacement is committed.
            if clonefile(url.path, temporary.path, 0) != 0 {
                try manager.copyItem(at: url, to: temporary)
            }
        } else {
            try Data().write(to: temporary)
        }

        let handle = try FileHandle(forUpdating: temporary)
        var hash = prefix
        var nextOffset = offset
        var nextPrefix = prefix
        do {
            // A changed or restored file must match the exact bytes we last committed.
            if let digest, source != stamp || source?.hasCoarseTimestamps == true {
                var actual = SHA256()
                while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    actual.update(data: chunk)
                }
                guard actual.finalize() == digest else { throw CocoaError(.fileReadCorruptFile) }
            }
            try handle.seek(toOffset: offset)
            func write(_ data: Data) throws {
                try handle.write(contentsOf: data)
                hash.update(data: data)
            }
            if source == nil { try write(Data("[".utf8)) }
            let encoder = JSONEncoder()
            for (index, record) in records.enumerated() {
                if index > 0 || (source != nil && !replaceLast) { try write(Data(",".utf8)) }
                if replaceLast && index == records.count - 1 {
                    nextOffset = try handle.offset()
                    nextPrefix = hash
                }
                try write(encoder.encode(record))
            }
            if !replaceLast {
                nextOffset = try handle.offset()
                nextPrefix = hash
            }
            try write(Data("]".utf8))
            try handle.truncate(atOffset: handle.offset())
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }

        if let source {
            guard try FileStamp(url) == source else { throw CocoaError(.fileReadCorruptFile) }
            _ = try manager.replaceItemAt(url, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: url)
        }
        offset = nextOffset
        prefix = nextPrefix
        digest = hash.finalize()
        stamp = try? FileStamp(url)
    }

    // Avoid re-reading the entire session on every append. Check inode changes
    // as well as in-place writes, including edits that preserve the file length.
    private struct FileStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changed: Duration
        let modified: Duration
        let hasCoarseTimestamps: Bool

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw CocoaError(.fileReadCorruptFile)
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = .seconds(info.st_ctimespec.tv_sec) + .nanoseconds(info.st_ctimespec.tv_nsec)
            modified = .seconds(info.st_mtimespec.tv_sec) + .nanoseconds(info.st_mtimespec.tv_nsec)
            hasCoarseTimestamps = info.st_ctimespec.tv_nsec == 0 && info.st_mtimespec.tv_nsec == 0
        }
    }
}
