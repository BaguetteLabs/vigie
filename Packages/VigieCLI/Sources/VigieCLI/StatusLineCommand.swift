import Darwin
import Foundation
import Wire

/// `vigie statusline [--account <id>] [--then "<command>"]`: the bridge between Claude Code's status line and
/// Vigie's plan usage (`docs/decisions/plan-usage-statusline.md`).
///
/// Claude Code runs this command as its `statusLine` and feeds it a JSON document on stdin. The command keeps the
/// `rate_limits` of that document and nothing else, writes it atomically (temp file and rename, mode 0600) to the
/// Account's capture file under `AppEnvironment.statusLineDirectory`, and, with `--then`, runs the user's own
/// status line command with the same stdin and relays its stdout and exit status.
///
/// It must never disturb Claude Code: every error is swallowed and the exit status is 0 (the one exception is the
/// `--then` command's own exit status, relayed as it is). It reads at most 1 MiB, never touches the network and
/// never logs content.
public struct StatusLineCommand: Sendable {
    /// Stdin is read up to this many bytes; a longer document is not captured.
    public static let maxStdinBytes = 1 << 20
    /// The `--then` command is stopped after this long; its output is then dropped.
    public static let thenTimeout: TimeInterval = 2
    /// How much of the `--then` output is relayed.
    public static let maxThenOutputBytes = 1 << 20
    public static let defaultAccount = "default"
    static let thenGrace: TimeInterval = 0.5

    /// The parsed arguments. Unknown arguments are ignored: a status line command must not fail on them.
    public struct Options: Equatable, Sendable {
        /// nil when `--account` named an invalid id (nothing is captured then).
        public var account: String?
        public var then: String?

        public init(account: String? = StatusLineCommand.defaultAccount, then: String? = nil) {
            self.account = account
            self.then = then
        }

        public static func parse(_ arguments: [String]) -> Options {
            var options = Options()
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                if argument == "--account", index + 1 < arguments.count {
                    let value = arguments[index + 1]
                    options.account = StatusLineCapture.isValidAccountID(value) ? value : nil
                    index += 2
                } else if argument == "--then", index + 1 < arguments.count {
                    options.then = arguments[index + 1]
                    index += 2
                } else {
                    index += 1
                }
            }
            return options
        }
    }

    /// What was on stdin.
    public struct Input: Sendable {
        public var data: Data
        /// More than ``StatusLineCommand/maxStdinBytes`` arrived; `data` holds the first ones.
        public var truncated: Bool

        public init(data: Data, truncated: Bool = false) {
            self.data = data
            self.truncated = truncated
        }
    }

    /// The exit status and the bytes for stdout.
    public struct Result: Equatable, Sendable {
        public var status: Int32
        public var output: Data
    }

    public var options: Options
    public var environment: AppEnvironment
    public var now: @Sendable () -> Date
    public var thenTimeout: TimeInterval

    public init(
        options: Options, environment: AppEnvironment = .current, now: @escaping @Sendable () -> Date = { Date() },
        thenTimeout: TimeInterval = StatusLineCommand.thenTimeout
    ) {
        self.options = options
        self.environment = environment
        self.now = now
        self.thenTimeout = thenTimeout
    }

    /// Stdin up to ``maxStdinBytes``; empty when stdin is a terminal.
    public static func liveInput() -> Input { read(from: .standardInput) }

    /// `handle` up to ``maxStdinBytes``; empty when it is a terminal.
    static func read(from handle: FileHandle) -> Input {
        guard isatty(handle.fileDescriptor) == 0 else { return Input(data: Data()) }
        var data = Data()
        while data.count <= maxStdinBytes {
            guard let chunk = try? handle.read(upToCount: min(65536, maxStdinBytes + 1 - data.count)),
                !chunk.isEmpty
            else { break }
            data.append(chunk)
        }
        guard data.count > maxStdinBytes else { return Input(data: data) }
        return Input(data: data.prefix(maxStdinBytes), truncated: true)
    }

    public func run(input: Input) -> Result {
        if !input.truncated { capture(input.data) }
        guard let command = options.then, !command.isEmpty else { return Result(status: 0, output: Data()) }
        return runThen(command, stdin: input.data)
    }

    // MARK: Capture

    /// Writes the Account's capture file; does nothing when stdin has no `rate_limits` or on any error.
    func capture(_ data: Data) {
        guard let account = options.account, let url = environment.statusLineFileURL(account: account),
            let json = try? JSONDecoder().decode(JSONValue.self, from: data),
            let limits = StatusLineCapture.extractRateLimits(from: json)
        else { return }
        let capture = StatusLineCapture(account: account, capturedAt: now(), rateLimits: limits)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(capture) else { return }
        Self.writeAtomically(bytes, to: url)
    }

    /// Temp file in the same folder (mode 0600), then `rename` over the target.
    static func writeAtomically(_ data: Data, to url: URL) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        var ok = fchmod(fd, 0o600) == 0
        if ok {
            ok = data.withUnsafeBytes { buffer -> Bool in
                var offset = 0
                while offset < buffer.count {
                    let count = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if count < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += count
                }
                return true
            }
        }
        close(fd)
        if !ok || rename(temp.path, url.path) != 0 { unlink(temp.path) }
    }

    // MARK: --then

    /// Runs `command` through `/bin/sh -c` with `stdin` piped in. Its stdout and exit status are the result; a
    /// command that cannot start, runs past the timeout or is killed by a signal gives no output and status 0.
    func runThen(_ command: String, stdin: Data) -> Result {
        signal(SIGPIPE, SIG_IGN)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return Result(status: 0, output: Data()) }

        let collected = Collector(limit: Self.maxThenOutputBytes)
        let readerDone = DispatchSemaphore(value: 0)
        let reading = output.fileHandleForReading
        Thread.detachNewThread {
            while let chunk = try? reading.read(upToCount: 4096), !chunk.isEmpty { collected.append(chunk) }
            readerDone.signal()
        }
        let writing = input.fileHandleForWriting
        Thread.detachNewThread {
            try? writing.write(contentsOf: stdin)
            try? writing.close()
        }

        if exited.wait(timeout: .now() + thenTimeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + Self.thenGrace) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            return Result(status: 0, output: Data())
        }
        // A grandchild may keep the pipe open: take what arrived.
        _ = readerDone.wait(timeout: .now() + Self.thenGrace)
        let status = process.terminationReason == .exit ? process.terminationStatus : 0
        return Result(status: status, output: collected.data)
    }

    /// Output collected by the reader thread.
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes = Data()
        private let limit: Int

        init(limit: Int) { self.limit = limit }

        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            if bytes.count < limit { bytes.append(chunk.prefix(limit - bytes.count)) }
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return bytes
        }
    }
}
