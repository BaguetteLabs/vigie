import Darwin
import Foundation

/// The arguments after `vigie hook <agent>` (Story 8.1, AD-22).
///
/// Codex runs its `notify` program with the event as one JSON argument appended last, not on stdin:
/// `vigie hook codex '<json>'`. The wrapper form (a `notify` program that was already set) is
/// `vigie hook codex --chain <original argv> '<json>'`: the original program runs first with the same arguments,
/// then the event is forwarded.
public struct HookArguments: Equatable, Sendable {
    /// The program to run first with `chainArgv + [payload]`; empty without `--chain`.
    public var chainArgv: [String]
    /// The event JSON the agent passed as its last argument; nil when there is none.
    public var payload: String?

    public static let chainFlag = "--chain"
    /// A chained program that runs longer than this is stopped; the event is forwarded anyway.
    public static let chainTimeout: Duration = .seconds(10)

    public init(chainArgv: [String] = [], payload: String? = nil) {
        self.chainArgv = chainArgv
        self.payload = payload
    }

    /// `extra` is everything after the agent id. Without `--chain` the last argument is the payload. With it, every
    /// argument after the flag is the original argv followed by the payload (the last one).
    public static func parse(_ extra: [String]) -> HookArguments {
        guard let flag = extra.firstIndex(of: chainFlag) else {
            return HookArguments(payload: extra.last)
        }
        let rest = Array(extra[(flag + 1)...])
        guard let payload = rest.last else { return HookArguments() }
        return HookArguments(chainArgv: Array(rest.dropLast()), payload: payload)
    }

    /// The native event: stdin when it holds anything, else the payload argument.
    public func nativeInput(stdin: Data) -> Data {
        if stdin.isEmpty, let payload { return Data(payload.utf8) }
        return stdin
    }

    /// An absolute program as is; a bare name is looked up in `PATH` (what Codex itself would do), then in the usual
    /// install folders. nil when nothing executable is found.
    static func resolve(
        _ program: String, path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> URL? {
        if program.contains("/") { return URL(fileURLWithPath: program) }
        let folders = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for folder in folders where folder.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(program)
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    /// Runs the chained program (stdio closed) and waits for it up to `chainTimeout`. Never throws: a program
    /// that cannot start or fails must not stop the event from being forwarded.
    public func runChain() {
        guard let program = chainArgv.first, !program.isEmpty else { return }
        guard let executable = Self.resolve(program) else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = Array(chainArgv.dropFirst()) + (payload.map { [$0] } ?? [])
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return }
        let limit = Double(Self.chainTimeout.components.seconds)
        if exited.wait(timeout: .now() + limit) == .timedOut {
            process.terminate()
        }
    }
}
