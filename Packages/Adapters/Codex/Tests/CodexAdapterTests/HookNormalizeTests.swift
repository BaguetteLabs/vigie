import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// Native hook payloads (documented, not live-verified: `Fixtures/hooks-documented/README.md`).
@Suite struct HookNormalizeTests {
    static let sessionID = "019b0c11-5d2a-7a30-8e41-2f7c9b3d6a08"
    static let key = SessionKey(agentID: "codex", sessionID: sessionID)

    static func events(_ name: String) throws -> [AgentEvent] {
        CodexAdapter().normalize(NormalizeTests.hook(try FixtureCatalog.hookRaw(name)), sentAt: NormalizeTests.sentAt)
    }

    @Test(arguments: [
        ("session-start", AgentEvent.Name.sessionStart), ("user-prompt-submit", .promptSubmit),
        ("pre-tool-use", .toolStart), ("post-tool-use", .toolEnd), ("permission-request", .needsInput),
        ("stop", .turnEnd), ("session-end", .sessionEnd),
    ])
    func eachDocumentedEventMapsToOneEvent(name: String, expected: AgentEvent.Name) throws {
        let events = try Self.events(name)
        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.name == expected)
        let context = event.context
        #expect(context.sessionKey == Self.key)
        #expect(context.cwd?.path == "/Users/romain/www/project")
        #expect(context.tty == "/dev/ttys004")
        #expect(context.at == NormalizeTests.sentAt)
        #expect(context.agentProcess?.pid == 700)
    }

    @Test func sessionStartKeepsTheModel() throws {
        guard case .sessionStart(_, let model) = try #require(try Self.events("session-start").first) else {
            Issue.record("not session.start")
            return
        }
        #expect(model == "gpt-5.1-codex")
    }

    @Test func toolEventsKeepTheToolNameOnly() throws {
        guard case .toolStart(_, let tool) = try #require(try Self.events("pre-tool-use").first) else {
            Issue.record("not tool.start")
            return
        }
        #expect(tool == "Bash")
        let text = String(describing: try Self.events("post-tool-use"))
        #expect(!text.contains("rm -rf") && !text.contains("a b c") && !text.contains("call-0001"))
    }

    @Test func permissionRequestIsBlockedForApprovalWithoutText() throws {
        guard case .needsInput(_, let reason, let message) = try #require(try Self.events("permission-request").first)
        else {
            Issue.record("not needs.input")
            return
        }
        #expect(reason == .permissionPrompt)
        #expect(message == nil)
    }

    @Test func stopIsTurnEndWithoutTheAssistantText() throws {
        let events = try Self.events("stop")
        #expect(events.first?.name == .turnEnd)
        #expect(!String(describing: events).contains("renamed"))
        let prompt = String(describing: try Self.events("user-prompt-submit"))
        #expect(!prompt.contains("Rename the helper"))
    }

    @Test func sessionEndKeepsTheReason() throws {
        guard case .sessionEnd(_, let reason) = try #require(try Self.events("session-end").first) else {
            Issue.record("not session.end")
            return
        }
        #expect(reason == "exit")
    }

    @Test func unknownEventsAreIgnored() throws {
        #expect(try Self.events("future-event").isEmpty)
    }

    @Test(arguments: [
        JSONValue.object(["hook_event_name": .string("Stop")]),
        .object(["hook_event_name": .string("Stop"), "session_id": .string("")]),
        .object(["hook_event_name": .string("Stop"), "session_id": .number(4)]),
        .object(["hook_event_name": .string("Stop"), "session_id": .string(String(repeating: "x", count: 300))]),
        .object(["hook_event_name": .string("PreToolUse"), "session_id": .string("s")]),
        .object(["hook_event_name": .string("PreToolUse"), "session_id": .string("s"), "tool_name": .string("")]),
        .object(["hook_event_name": .number(1), "session_id": .string("s")]),
        .object(["hook_event_name": .null, "session_id": .string("s")]),
        .string("{not json"),
    ])
    func garbledHookPayloadsEmitNothing(raw: JSONValue) {
        #expect(CodexAdapter().normalize(NormalizeTests.hook(raw), sentAt: NormalizeTests.sentAt).isEmpty)
    }

    @Test func unknownFieldsAreIgnored() throws {
        var raw = try FixtureCatalog.hookRaw("stop")
        guard case .object(var members) = raw else { return }
        members["something_new"] = .object(["a": .array([.number(1)])])
        raw = .object(members)
        #expect(CodexAdapter().normalize(NormalizeTests.hook(raw), sentAt: NormalizeTests.sentAt).count == 1)
    }

    @Test func aHookPayloadIsNativeAndANotifyPayloadIsNot() throws {
        let adapter = CodexAdapter()
        #expect(adapter.isNativeHook(NormalizeTests.hook(try FixtureCatalog.hookRaw("stop"))))
        #expect(!adapter.isNativeHook(NormalizeTests.hook(try FixtureCatalog.raw("agent-turn-complete"))))
    }

    @Test func notifyStillWorksNextToHooks() throws {
        let events = try CodexAdapter().normalize(
            NormalizeTests.hook(FixtureCatalog.raw("agent-turn-complete")), sentAt: NormalizeTests.sentAt)
        #expect(events.first?.name == .turnEnd)
    }
}
