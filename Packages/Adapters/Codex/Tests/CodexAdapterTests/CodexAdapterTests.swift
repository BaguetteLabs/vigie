import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

// MARK: - Fixtures and version gate

@Suite struct FixtureCatalogTests {
    @Test func fixtureVersionsMatchTheSupportMatrix() throws {
        let versions = FixtureCatalog.versions
        #expect(versions == ["0.167.0"])
        let semvers = versions.compactMap { AgentVersion(raw: $0).semver }
        #expect(semvers.count == versions.count)
        for version in versions {
            #expect(
                CodexAdapter.supportMatrix.support(for: AgentVersion(raw: version))
                    == .supported(AgentVersion(raw: version)))
        }
        for range in CodexAdapter.supportMatrix.testedRanges {
            #expect(semvers.contains(range.upperBound))
        }
    }

    @Test func notesRecordWhatIsObservableAndWhatIsNotVerified() throws {
        let notes = FixtureCatalog.root.appendingPathComponent("0.167.0/NOTES.md")
        let text = try String(contentsOf: notes, encoding: .utf8)
        #expect(text.contains("native hooks"))
        #expect(text.contains("PermissionRequest"))
        #expect(text.contains("NOT live-verified"))
    }
}

@Suite struct VersionGateTests {
    @Test(arguments: [
        ("codex-cli 0.167.0", "supported"), ("codex-cli 0.167.4", "assumed"), ("codex-cli 0.168.0", "unsupported"),
        ("codex-cli 0.166.9", "unsupported"), ("codex-cli 1.0.0", "unsupported"), ("garbage", "unsupported"),
        ("", "unknown"),
    ])
    func classifiesVersions(output: String, expected: String) {
        let support = CodexAdapter().support(for: AgentVersion(raw: output))
        let label =
            switch support {
            case .supported: "supported"
            case .assumed: "assumed"
            case .unsupported: "unsupported"
            case .notInstalled: "notInstalled"
            case .unknown: "unknown"
            }
        #expect(label == expected)
        #expect(support.emitsEvents == (expected != "unsupported"))
    }

    @Test func notInstalledEmitsNothing() {
        #expect(CodexAdapter().support(for: nil) == .notInstalled)
    }

    @Test func unsupportedVersionDropsEveryEvent() throws {
        let adapter = CodexAdapter()
        let hook = NormalizeTests.hook(try FixtureCatalog.raw("agent-turn-complete"))
        let unsupported = adapter.support(for: AgentVersion(raw: "codex-cli 0.200.0"))
        #expect(adapter.normalize(hook, sentAt: NormalizeTests.sentAt, support: unsupported).isEmpty)
        let supported = adapter.support(for: AgentVersion(raw: "codex-cli 0.167.0"))
        #expect(adapter.normalize(hook, sentAt: NormalizeTests.sentAt, support: supported).count == 1)
    }

    @Test func detectsTheVersionWithTheResolvedExecutable() async throws {
        let runner = RecordingRunner(.success("codex-cli 0.167.0\n"))
        let context = makeContext(paths: ["codex": URL(fileURLWithPath: "/Users/romain/.local/bin/codex")])
        let version = await CodexAdapter(runner: runner).detectVersion(context: context)
        #expect(version?.semver == AgentVersion.Semver(0, 167, 0))
        let call = try #require(runner.calls.first)
        #expect(call.0.path == "/Users/romain/.local/bin/codex")
        #expect(call.1 == ["--version"])
        #expect(call.2 == CodexAdapter.versionTimeout)
    }

    @Test func missingCLIIsNotInstalledAndAFailingOneIsUnknown() async {
        let missing = await CodexAdapter(runner: RecordingRunner(.success(""))).detectVersion(context: makeContext())
        #expect(missing == nil)
        let context = makeContext(paths: ["codex": URL(fileURLWithPath: "/x/codex")])
        let failing = await CodexAdapter(runner: RecordingRunner(.failure(.timedOut))).detectVersion(context: context)
        #expect(CodexAdapter().support(for: failing) == .unknown)
    }

    @Test func theSetupAlertTextNamesTheAdapterAndVersion() {
        // The alert text itself is Story 4.6's `agentsSessions.support.unsupported.title`
        // ("%1$@ adapter: CLI version %2$@ unsupported"); this adapter supplies the name.
        #expect(String(localizedEnglish: CodexAdapter().name) == "Codex")
    }

    @Test func capabilitiesAreHonest() {
        let capabilities = CodexAdapter().capabilities
        #expect(capabilities == [.hooks, .transcriptWatch, .logReader, .usage])
        #expect(CodexAdapter().logReader != nil && CodexAdapter().usageProvider != nil)
    }

    @Test func settingsDefaultToAskAndKeepExecutableLocal() throws {
        let settings = CodexAdapter().settings
        #expect(settings.map(\.key) == ["executable", "notify_conflict", "usage_providers"])
        let conflict = try #require(settings.first { $0.key == "notify_conflict" })
        if case .enumeration(let options, let defaultValue) = conflict.kind {
            #expect(options == ["ask", "run_both"] && defaultValue == "ask")
        } else {
            Issue.record("notify_conflict must be an enumeration")
        }
    }
}

// MARK: - Normalize

@Suite struct NormalizeTests {
    static let sentAt = Date(timeIntervalSince1970: 1_800_000_000.5)
    static let ancestors = [
        ProcessInfoEntry(pid: 700, ppid: 699, name: "codex", startTime: Date(timeIntervalSince1970: 1_799_999_000)),
        ProcessInfoEntry(pid: 699, ppid: 1, name: "zsh", startTime: nil),
    ]

    static func hook(_ raw: JSONValue, env: [String: String] = ["TERM_PROGRAM": "ghostty"]) -> HookPayload {
        HookPayload(agent: "codex", raw: raw, tty: "/dev/ttys004", env: env, ancestors: ancestors)
    }

    @Test(arguments: ["agent-turn-complete", "agent-turn-complete.no-client"])
    func turnCompleteIsTurnEnd(name: String) throws {
        let events = CodexAdapter().normalize(Self.hook(try FixtureCatalog.raw(name)), sentAt: Self.sentAt)
        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.name == .turnEnd)
        let context = event.context
        #expect(context.sessionKey == SessionKey(agentID: "codex", sessionID: "019a8b3c-2f4e-7c10-9d55-3a6e1b7f0c21"))
        #expect(context.cwd?.path == "/Users/romain/www/project")
        #expect(context.tty == "/dev/ttys004")
        #expect(context.at == Self.sentAt)
        #expect(context.agentProcess?.pid == 700)
    }

    @Test func unknownTypeEmitsNothing() throws {
        #expect(
            CodexAdapter().normalize(Self.hook(try FixtureCatalog.raw("future-event")), sentAt: Self.sentAt).isEmpty)
    }

    @Test(arguments: [
        JSONValue.null, .string("{not json"), .array([.string("agent-turn-complete")]), .number(3), .bool(true),
        .object([:]), .object(["type": .string("agent-turn-complete")]),
        .object(["type": .string("agent-turn-complete"), "thread-id": .string("")]),
        .object(["type": .string("agent-turn-complete"), "thread-id": .number(7)]),
        .object(["type": .number(1), "thread-id": .string("t")]),
    ])
    func garbledPayloadsEmitNothing(raw: JSONValue) {
        #expect(CodexAdapter().normalize(Self.hook(raw), sentAt: Self.sentAt).isEmpty)
    }

    @Test func aMissingCwdStillYieldsTheEvent() throws {
        let raw: JSONValue = .object(["type": .string("agent-turn-complete"), "thread-id": .string("t1")])
        let event = try #require(CodexAdapter().normalize(Self.hook(raw), sentAt: Self.sentAt).first)
        #expect(event.context.cwd == nil)
    }

    @Test func agentProcessIsTheCodexAncestorNeverAShell() {
        let adapter = CodexAdapter()
        #expect(adapter.agentProcess(in: Self.ancestors, environment: [:])?.pid == 700)
        let shellOnly = [ProcessInfoEntry(pid: 5, ppid: 1, name: "zsh", startTime: nil)]
        #expect(adapter.agentProcess(in: shellOnly, environment: [:]) == nil)
        let node = [ProcessInfoEntry(pid: 6, ppid: 1, name: "node", startTime: nil)]
        #expect(adapter.agentProcess(in: node, environment: [:])?.pid == 6)
    }
}
