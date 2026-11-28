import Foundation
import Synchronization
import Testing
import Wire

@testable import VigieCLI

/// Serialized: the signal tests send SIGINT, SIGTERM or SIGHUP to this process while a run is active.
@Suite(.serialized) struct RunCommandTests {
    static let fixedDate = Date(timeIntervalSince1970: 1_793_000_000.5)
    static let ancestors = [
        ProcessInfoEntry(pid: 500, ppid: 400, name: "vigie", startTime: nil),
        ProcessInfoEntry(pid: 400, ppid: 300, name: "zsh", startTime: nil),
        ProcessInfoEntry(pid: 300, ppid: 1, name: "ghostty", startTime: nil),
    ]
    static let caller = AgentCommand.Caller(
        tty: "/dev/ttys004", environment: ["TERM_PROGRAM": "ghostty", "SECRET_TOKEN": "nope"],
        ancestors: ancestors, currentDirectory: "/Users/me/www")

    /// One sent line and the instant its budget started from.
    struct Sent {
        var payload: GenericAgentPayload
        var start: ContinuousClock.Instant
    }

    final class Recorder: Sendable {
        private let sent = Mutex<[Sent]>([])
        var all: [Sent] { sent.withLock { $0 } }
        var payloads: [GenericAgentPayload] { all.map(\.payload) }

        var deliver: RunCommand.Deliver {
            { line, start in
                if let envelope = try? Envelope.decodeLine(line),
                    let payload = try? envelope.payload.decode(as: GenericAgentPayload.self)
                {
                    self.sent.withLock { $0.append(Sent(payload: payload, start: start)) }
                }
                return .sent
            }
        }
    }

    static func command(_ words: [String], startedAt: ContinuousClock.Instant = .now) -> RunCommand {
        RunCommand(
            command: words, caller: caller, sessionID: "S1", startedAt: startedAt, now: { fixedDate },
            path: "/usr/bin:/bin")
    }

    static func run(_ words: [String]) -> (status: Int32, sent: [GenericAgentPayload], errors: [String]) {
        let recorder = Recorder()
        var errors: [String] = []
        let status = command(words).run(deliver: recorder.deliver, errorOutput: { errors.append($0) })
        return (status, recorder.payloads, errors)
    }

    // MARK: Parsing

    @Test func parseNeedsSeparatorAndCommand() throws {
        #expect(try RunCommand.parse(arguments: ["--", "make", "deploy"]) == ["make", "deploy"])
        #expect(throws: RunCommand.ArgumentError.missingSeparator) { try RunCommand.parse(arguments: []) }
        #expect(throws: RunCommand.ArgumentError.missingSeparator) { try RunCommand.parse(arguments: ["make"]) }
        #expect(throws: RunCommand.ArgumentError.missingCommand) { try RunCommand.parse(arguments: ["--"]) }
        #expect(throws: RunCommand.ArgumentError.missingCommand) { try RunCommand.parse(arguments: ["--", ""]) }
    }

    @Test func cliPrintsUsageToStderrAndExits64() {
        for arguments in [["run"], ["run", "make"], ["run", "--"]] {
            var output: [String] = []
            var errors: [String] = []
            let status = CLI.run(
                arguments: arguments, errorOutput: { errors.append($0) }, output: { output.append($0) })
            #expect(status == 64)
            #expect(output.isEmpty)
            #expect(errors.count == 1)
            #expect(errors[0].contains("vigie run -- <command> [args]"))
        }
    }

    // MARK: Program resolution (no /usr/bin/env)

    @Test func resolveKeepsAbsoluteAndSearchesPathThenInstallFolders() {
        #expect(RunCommand.resolve("/opt/x/tool", path: "") == "/opt/x/tool")
        #expect(RunCommand.resolve("true", path: "/nonexistent:/usr/bin") == "/usr/bin/true")
        #expect(RunCommand.resolve("true", path: "") == "/usr/bin/true")
        #expect(RunCommand.resolve("true", path: "relative:/usr/bin") == "/usr/bin/true")
        #expect(RunCommand.resolve("definitely-not-a-program-xyz", path: "/usr/bin") == nil)
    }

    @Test func unknownProgramExits127WithOneStderrLineAndNoEvent() {
        let result = Self.run(["definitely-not-a-program-xyz"])
        #expect(result.status == 127)
        #expect(result.sent.isEmpty)
        #expect(result.errors.count == 1)
    }

    // MARK: Events

    @Test func startEventDescribesTheRun() {
        let result = Self.run(["sh", "-c", "exit 0"])
        let start = result.sent.first
        #expect(start?.agent == "run")
        #expect(start?.session == "S1")
        #expect(start?.status == .working)
        #expect(start?.message == "sh -c exit 0")
        #expect(start?.cwd == "/Users/me/www")
        #expect(start?.tty == "/dev/ttys004")
        #expect(start?.ancestors.first?.name == "vigie")
        #expect(start?.env["SECRET_TOKEN"] == nil)
        #expect(start?.env["TERM_PROGRAM"] == "ghostty")
        #expect(start?.end == false)
    }

    @Test func exitZeroGivesDone() {
        let result = Self.run(["/usr/bin/true"])
        #expect(result.status == 0)
        #expect(result.sent.map(\.status) == [.working, .done])
        #expect(result.sent.map(\.session) == ["S1", "S1"])
        #expect(result.sent[1].message == nil)
        #expect(result.errors.isEmpty)
    }

    @Test func bareNameIsFoundInPath() {
        let result = Self.run(["true"])
        #expect(result.status == 0)
        #expect(result.sent.map(\.status) == [.working, .done])
    }

    @Test func exitOneGivesFailedWithTheCode() {
        let result = Self.run(["/usr/bin/false"])
        #expect(result.status == 1)
        #expect(result.sent.map(\.status) == [.working, .failed])
        #expect(result.sent[1].message == "FAILED · EXIT 1")
    }

    @Test func exitCodePassesThrough() {
        let result = Self.run(["sh", "-c", "exit 7"])
        #expect(result.status == 7)
        #expect(result.sent.last?.status == .failed)
        #expect(result.sent.last?.message == "FAILED · EXIT 7")
    }

    @Test func deathBySignalExitsWith128PlusN() {
        let result = Self.run(["sh", "-c", "kill -9 $$"])
        #expect(result.status == 137)
        #expect(result.sent.last?.status == .failed)
        #expect(result.sent.last?.message == "FAILED · EXIT 137")
    }

    @Test func startBudgetRunsFromProcessStartAndLaterSendsGetAFreshOne() {
        let recorder = Recorder()
        let begun = ContinuousClock.now.advanced(by: .seconds(-1))
        _ = Self.command(["/usr/bin/true"], startedAt: begun).run(deliver: recorder.deliver)
        let sent = recorder.all
        #expect(sent.count == 2)
        #expect(sent[0].start == begun)
        #expect(sent[1].start > begun)
    }

    // MARK: Signals

    @Test func sigintIsIgnoredByTheWrapperAndEndsTheSessionWithoutAlert() {
        let recorder = Recorder()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGINT) }
        let status = Self.command(["sh", "-c", "sleep 0.8; exit 3"]).run(deliver: recorder.deliver)
        #expect(status == 3)
        let sent = recorder.payloads
        #expect(sent.map(\.status) == [.working, nil])
        #expect(sent.last?.end == true)
        #expect(!sent.contains { $0.status == .failed })
    }

    @Test func sigtermIsForwardedToTheChild() {
        let recorder = Recorder()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGTERM) }
        let status = Self.command(["/bin/sleep", "20"]).run(deliver: recorder.deliver)
        #expect(status == 128 + SIGTERM)
        #expect(recorder.payloads.last?.status == .failed)
        #expect(recorder.payloads.last?.message == "FAILED · EXIT 143")
    }

    @Test func sighupIsForwardedToTheChild() {
        let recorder = Recorder()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGHUP) }
        let status = Self.command(["/bin/sleep", "20"]).run(deliver: recorder.deliver)
        #expect(status == 128 + SIGHUP)
    }

    @Test func handlersAreRestoredAfterTheRun() {
        _ = Self.run(["/usr/bin/true"])
        var action = sigaction()
        sigaction(SIGINT, nil, &action)
        let ignored = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == 1  // SIG_IGN
        #expect(!ignored)
    }

    @Test func childSeesDefaultSigintNotAnInheritedIgnore() {
        // `kill -INT $$` in the child must kill it (status 130); an inherited SIG_IGN would let it exit 0.
        let result = Self.run(["sh", "-c", "kill -INT $$; sleep 1; exit 0"])
        #expect(result.status == 130)
    }

    // MARK: Whole CLI path

    @Test func cliSpoolsBothEventsWhenVigieIsOffAndPrintsNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vigie-run-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spool = folder.appendingPathComponent("spool/spool.jsonl")
        let delivery = Delivery(
            socketPath: folder.appendingPathComponent("s.sock").path, spoolURL: spool,
            deadline: .now.advanced(by: HookCommand.budget))
        var output: [String] = []
        var errors: [String] = []
        let status = CLI.run(
            arguments: ["run", "--", "sh", "-c", "exit 2"], delivery: delivery, runCaller: { Self.caller },
            runSessionID: { "S2" }, now: { Self.fixedDate }, errorOutput: { errors.append($0) },
            output: { output.append($0) })
        #expect(status == 2)
        #expect(output.isEmpty)
        #expect(errors.isEmpty)
        let lines = try String(contentsOf: spool, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        let payloads = try lines.map {
            try Envelope.decodeLine(Data($0.utf8)).payload.decode(as: GenericAgentPayload.self)
        }
        #expect(payloads.map(\.status) == [.working, .failed])
        #expect(payloads.last?.message == "FAILED · EXIT 2")
    }
}
