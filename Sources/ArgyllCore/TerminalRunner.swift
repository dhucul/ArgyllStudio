import Foundation
import Darwin
import CArgyllPTY

/// One interactive process, with output and completion delivered in order on the main queue.
@MainActor
public final class TerminalRunner {
    public private(set) var isRunning = false
    public var processIdentifier: pid_t? { isRunning ? pid : nil }
    private var pid: pid_t = 0
    private var inputChannel: DispatchIO?
    private var generation = UUID()
    public init() {}

    public func start(executable: URL, arguments: [String], directory: URL,
                      output: @escaping (String) -> Void, completion: @escaping (Int32) -> Void) throws {
        guard !isRunning else { throw ArgumentError.invalid("A command is already running.") }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ArgumentError.invalid("Executable not found: \(executable.path)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ArgumentError.invalid("Working directory does not exist: \(directory.path)")
        }
        let strings = ([executable.path] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv = strings + [nil]
        var descriptor: Int32 = -1
        let child = argv.withUnsafeMutableBufferPointer { buffer in
            argyll_spawn(executable.path, buffer.baseAddress, directory.path, &descriptor)
        }
        guard child > 0 else { throw ArgumentError.invalid("Could not open a terminal: \(String(cString: strerror(errno)))") }
        // The reader and writer have independent descriptor lifetimes. DispatchIO
        // services writes in submission order and handles partial writes.
        let writer = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard writer >= 0 else {
            Darwin.kill(child, SIGKILL)
            Darwin.close(descriptor)
            _ = argyll_wait(child)
            throw ArgumentError.invalid("Could not open terminal input.")
        }
        inputChannel = DispatchIO(type: .stream, fileDescriptor: writer, queue: .main) { _ in
            Darwin.close(writer)
        }
        pid = child; isRunning = true
        let token = UUID(); generation = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 4096), pending = Data()
            while true {
                let count = Darwin.read(descriptor, &bytes, bytes.count)
                if count > 0 {
                    pending.append(contentsOf: bytes.prefix(count))
                    // Preserve UTF-8 scalars split across terminal reads.
                    let length = pending.count - Self.incompleteUTF8Suffix(in: pending)
                    if length > 0 {
                        let text = String(decoding: pending.prefix(length), as: UTF8.self)
                        pending.removeFirst(length)
                        DispatchQueue.main.sync { output(text) }
                    }
                } else if count < 0, errno == EAGAIN {
                    // DispatchIO may set O_NONBLOCK on the shared PTY file description.
                    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    if poll(&event, 1, -1) < 0 && errno != EINTR { break }
                } else if count < 0, errno == EINTR { continue } else { break }
            }
            if !pending.isEmpty {
                let text = String(decoding: pending, as: UTF8.self)
                DispatchQueue.main.sync { output(text) }
            }
            let status = Int32(argyll_wait(child))
            DispatchQueue.main.async {
                Darwin.close(descriptor)
                guard let self, self.generation == token else { return }
                self.inputChannel?.close(flags: .stop); self.inputChannel = nil
                self.pid = 0; self.isRunning = false
                completion(status)
            }
        }
    }

    private nonisolated static func incompleteUTF8Suffix(in bytes: Data) -> Int {
        let tail = bytes.suffix(3)
        guard let start = tail.lastIndex(where: { $0 & 0xc0 != 0x80 }) else { return 0 }
        let lead = bytes[start]
        let length: Int
        switch lead {
        case 0xc2...0xdf: length = 2
        case 0xe0...0xef: length = 3
        case 0xf0...0xf4: length = 4
        default: return 0
        }
        let available = bytes.endIndex - start
        guard available < length else { return 0 }
        if available > 1 {
            let second = bytes[start + 1]
            if (lead == 0xe0 && second < 0xa0) || (lead == 0xed && second >= 0xa0)
                || (lead == 0xf0 && second < 0x90) || (lead == 0xf4 && second >= 0x90) { return 0 }
        }
        return available
    }

    public func send(_ text: String) { send(text) { _ in } }

    public func send(_ text: String, completion: @escaping (Bool) -> Void) {
        guard isRunning, let inputChannel else { completion(false); return }
        let data = Array(text.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        inputChannel.write(offset: 0, data: data, queue: .main) { done, _, error in
            if done { completion(error == 0) }
        }
    }
    public func cancel() {
        guard isRunning else { return }
        let child = pid, token = generation
        inputChannel?.close(flags: .stop); inputChannel = nil
        argyll_signal(child, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isRunning, self.generation == token else { return }
            argyll_signal(child, SIGKILL)
        }
    }
}
