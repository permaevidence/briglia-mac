import Darwin
import Foundation

/// Runs one program to its end, within a time limit (Beta B design §3.3 steps 5–6): the system's `tar`, and the staged
/// CLI's own `bundle-check` and `--version`. Its environment is exactly the one given; its standard input is the given
/// descriptor or nothing. It never runs past its limit: a polite stop, then a forced one 5 s later.
public struct ToolRun: Sendable {
    public struct Ran: Equatable, Sendable {
        /// The exit status; -1 when it could not run or did not end in time.
        public var status: Int32
        public var output: String
        public var errors: String
        public init(status: Int32, output: String = "", errors: String = "") { self.status = status; self.output = output; self.errors = errors }
    }

    public struct Job: Sendable {
        public var program: String
        public var arguments: [String]
        public var environment: [String: String]
        /// The folder it runs in.
        public var directory: String
        /// A descriptor to read as its standard input (the caller keeps it open), or none.
        public var input: Int32?
        public var limit: TimeInterval
        public init(program: String, arguments: [String], environment: [String: String] = ToolRun.plainEnvironment, directory: String = "/",
                    input: Int32? = nil, limit: TimeInterval) {
            self.program = program; self.arguments = arguments; self.environment = environment; self.directory = directory
            self.input = input; self.limit = limit
        }
    }

    public static let plainEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"]

    public var run: @Sendable (Job) -> Ran
    public init(run: @escaping @Sendable (Job) -> Ran) { self.run = run }

    public static let system = ToolRun { job in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: job.program)
        process.arguments = job.arguments
        process.environment = job.environment
        process.currentDirectoryURL = URL(fileURLWithPath: job.directory)
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = job.input.map { FileHandle(fileDescriptor: $0, closeOnDealloc: false) } ?? FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return Ran(status: -1) }
        let output = PipeReader(out.fileHandleForReading), errors = PipeReader(err.fileHandleForReading)
        var late = false
        if ended.wait(timeout: .now() + job.limit) == .timedOut {
            late = true
            process.terminate()
            if ended.wait(timeout: .now() + 5) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = ended.wait(timeout: .now() + 5)
            }
        }
        // What it printed: a pipe something it started still holds open is not waited for long.
        _ = output.done.wait(timeout: .now() + 2)
        _ = errors.done.wait(timeout: .now() + 2)
        if late || process.isRunning { return Ran(status: -1, output: output.text, errors: errors.text) }
        return Ran(status: process.terminationStatus, output: output.text, errors: errors.text)
    }

    /// Reads a pipe to its end on a thread of its own, keeping at most 1 MiB.
    final class PipeReader: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var data = Data()
        var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }

        init(_ handle: FileHandle) {
            Thread.detachNewThread { [self] in
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    lock.lock()
                    if data.count < 1 << 20 { data.append(chunk.prefix((1 << 20) - data.count)) }
                    lock.unlock()
                }
                done.signal()
            }
        }
    }
}
