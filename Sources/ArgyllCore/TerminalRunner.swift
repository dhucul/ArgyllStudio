import Foundation
import Darwin
import CArgyllPTY

/// One interactive process, with output and completion delivered in order on the main queue.
@MainActor
public final class TerminalRunner {
    public private(set) var isRunning = false
    public var processIdentifier: pid_t? { isRunning ? pid : nil }
    private var pid: pid_t = 0
    private var master: Int32 = -1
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
        pid = child; master = descriptor; isRunning = true
        let token = UUID(); generation = token
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var bytes = [UInt8](repeating: 0, count: 4096), pending = Data()
            while true {
                let count = Darwin.read(descriptor, &bytes, bytes.count)
                if count > 0 {
                    pending.append(contentsOf: bytes.prefix(count))
                    // Preserve UTF-8 scalars split across terminal reads.
                    var length = pending.count
                    while length > 0, String(data: pending.prefix(length), encoding: .utf8) == nil { length -= 1 }
                    if length > 0 {
                        let text = String(decoding: pending.prefix(length), as: UTF8.self)
                        pending.removeFirst(length)
                        // Limit queued UI work if a failing tool floods its terminal.
                        DispatchQueue.main.sync { output(text) }
                    } else if pending.count > 8192 {
                        let text = String(decoding: pending, as: UTF8.self); pending.removeAll()
                        DispatchQueue.main.sync { output(text) }
                    }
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
                self.master = -1; self.pid = 0; self.isRunning = false
                completion(status)
            }
        }
    }

    public func send(_ text: String) {
        guard isRunning, master >= 0 else { return }
        let data = Array(text.utf8)
        data.withUnsafeBytes { pointer in _ = Darwin.write(master, pointer.baseAddress, pointer.count) }
    }
    public func cancel() {
        guard isRunning else { return }
        let child = pid, token = generation
        argyll_signal(child, SIGTERM)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.isRunning, self.generation == token else { return }
            argyll_signal(child, SIGKILL)
        }
    }
}
