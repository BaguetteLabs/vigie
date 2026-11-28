import Darwin
import Foundation
import Synchronization
import Wire

/// `vigie run -- <command> [args]`: runs any long command and reports it like an agent session (Story 8.4, FR-23,
/// AD-6 carve-out).
///
/// It sends an `agent.generic` event (agent `run`, status working, the command as the message, the current directory
/// as `cwd`, TTY and ancestors starting at this process so Focus and liveness follow `vigie run`), runs the command as a
/// child with inherited stdin, stdout and stderr, then sends `done` (exit 0), `failed` with `FAILED · EXIT <code>`, or
/// `end` when the user interrupted with Ctrl-C (a user interrupt is not a failure, so no alert).
///
/// The command's own output and exit code pass through: this type never writes to stdout or stderr. Only the event
/// sends follow the socket-else-spool rule, each with its own 150 ms budget. SIGINT is ignored here (the child gets it
/// from the terminal), SIGTERM and SIGHUP are forwarded to the child. The exit status is the child's, or 128 + n when
/// signal n killed it.
public struct RunCommand: Sendable {
    /// The agent id of every `vigie run` session; its row shows `RUN`.
    public static let agent = "run"
    /// Exit status for a usage error (`EX_USAGE`).
    public static let usageStatus: Int32 = 64
    /// Exit status when the program is not found (shell convention).
    public static let notFoundStatus: Int32 = 127
    /// Exit status when the program is found but cannot start (shell convention).
    public static let notExecutableStatus: Int32 = 126
    /// Signals this process forwards to the child.
    static let forwardedSignals: [Int32] = [SIGTERM, SIGHUP]

    /// Why the arguments were rejected.
    public enum ArgumentError: Error, Equatable, Sendable {
        /// No `--` right after `run`.
        case missingSeparator
        /// Nothing after `--`.
        case missingCommand
    }

    /// Sends one line; the second argument is the instant the 150 ms budget starts from.
    public typealias Deliver = @Sendable (_ line: Data, _ startedAt: ContinuousClock.Instant) -> Delivery.Outcome

    /// The command and its arguments.
    public var command: [String]
    public var caller: AgentCommand.Caller
    public var sessionID: String
    public var startedAt: ContinuousClock.Instant
    public var now: @Sendable () -> Date
    /// Search path for a bare program name.
    public var path: String

    public init(
        command: [String],
        caller: AgentCommand.Caller,
        sessionID: String = UUID().uuidString,
        startedAt: ContinuousClock.Instant = .now,
        now: @escaping @Sendable () -> Date = { Date() },
        path: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) {
        self.command = command
        self.caller = caller
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.now = now
        self.path = path
    }

    /// The caller of this process: ancestors start at `vigie run` itself, so the session's agent process (the first
    /// ancestor that is not a shell) is this process (A81).
    public static func liveCaller() -> AgentCommand.Caller {
        let ancestors = ProcessInspector.ancestors(of: getpid())
        return AgentCommand.Caller(
            tty: ProcessInspector.ttyPath(ancestors: ancestors),
            environment: ProcessInfo.processInfo.environment,
            ancestors: ancestors,
            currentDirectory: FileManager.default.currentDirectoryPath)
    }

    /// Parses the arguments after `run`: `--`, then the program and its arguments.
    public static func parse(arguments: [String]) throws(ArgumentError) -> [String] {
        guard arguments.first == "--" else { throw .missingSeparator }
        let command = Array(arguments.dropFirst())
        guard let program = command.first, !program.isEmpty else { throw .missingCommand }
        return command
    }

    /// An absolute program as is; a bare name is looked up in `path`, then in the usual install folders. Never through
    /// `/usr/bin/env` (AD-19 guard). nil when nothing executable is found.
    public static func resolve(_ program: String, path: String) -> String? {
        if program.contains("/") { return program }
        let folders = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for folder in folders where folder.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(program).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// The command line as the session's last action.
    public var commandLine: String { command.joined(separator: " ") }

    /// The `FAILED · EXIT <code>` text (UX-DR105).
    public static func failedMessage(code: Int32) -> String {
        String(format: String(localized: "cli.run.failedMessage", bundle: CLIResources.bundle), Int(code))
    }

    /// The payload for one transition.
    public func payload(status: GenericStatus?, end: Bool = false, message: String? = nil) -> GenericAgentPayload {
        GenericAgentPayload(
            agent: Self.agent, session: sessionID, status: status, end: end,
            cwd: caller.currentDirectory, message: message, tty: caller.tty,
            env: HookPayload.filterEnvironment(caller.environment),
            ancestors: Array(caller.ancestors.prefix(HookPayload.maxAncestors)))
    }

    private func send(_ payload: GenericAgentPayload, at start: ContinuousClock.Instant, via deliver: Deliver) {
        guard
            let line = try? Envelope(topic: Topic.agentGeneric, sentAt: now(), payload: JSONValue(encoding: payload))
                .encodeLine()
        else { return }
        _ = deliver(line, start)
    }

    /// Runs the command and returns its exit status. A program that cannot be found or started is reported on
    /// stderr by `errorOutput` and gives 127 or 126 with no event.
    public func run(deliver: Deliver, errorOutput: (String) -> Void = CLI.writeToStandardError) -> Int32 {
        guard let program = command.first, let executable = Self.resolve(program, path: path) else {
            errorOutput(
                String(
                    format: String(localized: "cli.run.error.notFound", bundle: CLIResources.bundle),
                    command.first ?? ""))
            return Self.notFoundStatus
        }
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            errorOutput(
                String(
                    format: String(localized: "cli.run.error.notExecutable", bundle: CLIResources.bundle),
                    command.first ?? ""))
            return Self.notExecutableStatus
        }
        send(payload(status: .working, message: commandLine), at: startedAt, via: deliver)
        let result = ChildProcess.run(executable: executable, arguments: command, forwarding: Self.forwardedSignals)
        guard let result else {
            errorOutput(
                String(
                    format: String(localized: "cli.run.error.notExecutable", bundle: CLIResources.bundle),
                    command.first ?? ""))
            send(payload(status: nil, end: true), at: .now, via: deliver)
            return Self.notExecutableStatus
        }
        let code = result.exitStatus
        if code == 0 {
            send(payload(status: .done), at: .now, via: deliver)
        } else if result.interrupted {
            send(payload(status: nil, end: true), at: .now, via: deliver)
        } else {
            send(payload(status: .failed, message: Self.failedMessage(code: code)), at: .now, via: deliver)
        }
        return code
    }
}

/// Runs one child with inherited stdio while this process ignores SIGINT and forwards other signals.
enum ChildProcess {
    struct Result: Sendable, Equatable {
        /// The child's exit code, or 128 + n when signal n killed it.
        var exitStatus: Int32
        /// True when this process received SIGINT while the child ran.
        var interrupted: Bool
    }

    private struct State {
        var pid: pid_t?
        var pending: [Int32] = []
        var interrupted = false
    }

    /// nil when the child could not be started.
    static func run(executable: String, arguments: [String], forwarding forwarded: [Int32]) -> Result? {
        let state = Mutex(State())
        let queue = DispatchQueue(label: "vigie.run.signals")
        var previous: [Int32: sigaction] = [:]
        var sources: [DispatchSourceSignal] = []
        defer {
            for source in sources { source.cancel() }
            for (number, action) in previous {
                var action = action
                sigaction(number, &action, nil)
            }
        }

        // A signal source needs the default action out of the way; SIG_IGN keeps the process alive meanwhile.
        for number in [SIGINT] + forwarded {
            var ignore = sigaction()
            ignore.__sigaction_u.__sa_handler = SIG_IGN
            var old = sigaction()
            sigaction(number, &ignore, &old)
            previous[number] = old
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                if number == SIGINT {
                    state.withLock { $0.interrupted = true }
                    return
                }
                let pid = state.withLock { state -> pid_t? in
                    if state.pid == nil { state.pending.append(number) }
                    return state.pid
                }
                if let pid { kill(pid, number) }
            }
            source.resume()
            sources.append(source)
        }

        guard let pid = spawn(executable: executable, arguments: arguments) else { return nil }
        let pending = state.withLock { state -> [Int32] in
            state.pid = pid
            defer { state.pending = [] }
            return state.pending
        }
        for number in pending { kill(pid, number) }

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return Result(exitStatus: 1, interrupted: false) }
        }
        let signalNumber = status & 0x7f
        let code: Int32 = signalNumber == 0 ? (status >> 8) & 0xff : 128 + signalNumber
        // Let a SIGINT that was already delivered be counted before reading the flag.
        queue.sync {}
        return Result(exitStatus: code, interrupted: state.withLock { $0.interrupted })
    }

    /// `posix_spawn` with the default dispositions and an empty mask restored for the child: an ignored signal stays
    /// ignored across `exec`, and the child must see Ctrl-C like any foreground program.
    private static func spawn(executable: String, arguments: [String]) -> pid_t? {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE] { sigaddset(&defaults, number) }
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv = arguments.map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, nil, &attributes, argv, envp) == 0 else { return nil }
        return pid
    }
}
