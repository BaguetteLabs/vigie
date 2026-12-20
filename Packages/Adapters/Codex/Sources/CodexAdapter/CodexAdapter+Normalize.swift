import AgentKit
import Foundation

extension CodexAdapter {
    /// The one `notify` event type Codex emits (docs: "currently only `agent-turn-complete`").
    static let turnCompleteType = "agent-turn-complete"

    /// Native hook `hook_event_name` values Vigie registers (Story 8.2 extension), in the order the installer writes
    /// them. Documented, not live-verified (`Tests/Fixtures/hooks-documented/README.md`).
    public static let hookEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop", "SessionEnd",
    ]

    /// Longest `session_id` or tool name kept; anything longer is not an id Codex wrote.
    static let maxIdentifierLength = 256

    /// Pure (SPEC §7.1). Two payload shapes reach `vigie hook codex`: a native hook (JSON on stdin, has
    /// `hook_event_name`, see ``normalizeHook(_:sentAt:)``) and the `notify` argument (below). Which one it is
    /// comes from the payload alone.
    ///
    /// The `notify` payload (JSON argument, kebab-case keys) → events:
    /// - `type == "agent-turn-complete"` with a non-empty `thread-id` → `turn.end` (the session is `thread-id`)
    /// - any other `type`, a payload that is not an object (garbled argument), or no `thread-id` → `[]`
    ///
    /// `notify` carries no start, prompt, tool, blocked or error event, and the text fields (`input-messages`,
    /// `last-assistant-message`) are never read.
    public func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] {
        if hook.raw["hook_event_name"] != nil { return normalizeHook(hook, sentAt: sentAt) }
        let raw = hook.raw
        guard raw["type"]?.stringValue == Self.turnCompleteType,
            let threadID = raw["thread-id"]?.stringValue, !threadID.isEmpty
        else { return [] }
        let cwd = raw["cwd"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let context = AgentEventContext(
            sessionKey: SessionKey(agentID: id, sessionID: threadID),
            cwd: cwd.map { URL(fileURLWithPath: $0, isDirectory: true) },
            tty: hook.tty,
            terminal: TerminalHint(env: hook.env),
            agentProcess: agentProcess(in: hook.ancestors, environment: hook.env),
            at: sentAt)
        return [.turnEnd(context)]
    }

    /// True for a native hook payload, false for a `notify` one (or anything else). The two have different session
    /// ids in the worst case, so only the `notify` shape is tied to a transcript session by folder.
    public func isNativeHook(_ hook: HookPayload) -> Bool {
        hook.raw["hook_event_name"] != nil
    }

    /// Pure (SPEC §7.1, AD-5). A native hook payload (stdin JSON; documented, not live-verified) → events:
    /// - `SessionStart` → `session.start` (`model` when present)
    /// - `UserPromptSubmit` → `prompt.submit` (the prompt text is never read)
    /// - `PreToolUse` / `PostToolUse` → `tool.start` / `tool.end` (`tool_name` only; `tool_input` and
    ///   `tool_response` are never read, as for Claude Code)
    /// - `PermissionRequest` → `needs.input(.permissionPrompt)`: it fires only when Codex is about to ask for
    ///   approval, so blocked means an approval prompt and nothing else. No message is kept.
    /// - `Stop` → `turn.end` (`last_assistant_message` is never read)
    /// - `SessionEnd` → `session.end` (`reason`)
    /// - any other event, or no usable `session_id` → `[]`
    ///
    /// `transcript_path` is not kept: no event field carries it and the rollout tailer finds the files itself.
    func normalizeHook(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] {
        let raw = hook.raw
        guard let event = raw["hook_event_name"]?.stringValue,
            let sessionID = Self.bounded(raw["session_id"])
        else { return [] }
        let context = AgentEventContext(
            sessionKey: SessionKey(agentID: id, sessionID: sessionID),
            cwd: Self.bounded(raw["cwd"], limit: 4096).map { URL(fileURLWithPath: $0, isDirectory: true) },
            tty: hook.tty,
            terminal: TerminalHint(env: hook.env),
            agentProcess: agentProcess(in: hook.ancestors, environment: hook.env),
            at: sentAt)
        switch event {
        case "SessionStart": return [.sessionStart(context, model: Self.bounded(raw["model"]))]
        case "UserPromptSubmit": return [.promptSubmit(context)]
        case "PreToolUse":
            return Self.bounded(raw["tool_name"]).map { [.toolStart(context, tool: $0)] } ?? []
        case "PostToolUse":
            return Self.bounded(raw["tool_name"]).map { [.toolEnd(context, tool: $0)] } ?? []
        case "PermissionRequest": return [.needsInput(context, reason: .permissionPrompt, message: nil)]
        case "Stop": return [.turnEnd(context)]
        case "SessionEnd": return [.sessionEnd(context, reason: Self.bounded(raw["reason"]))]
        default: return []
        }
    }

    private static func bounded(_ value: JSONValue?, limit: Int = maxIdentifierLength) -> String? {
        guard let text = value?.stringValue, !text.isEmpty, text.utf8.count <= limit else { return nil }
        return text
    }

    /// Pure (AD-5). `notify` runs as a child of Codex: the first ancestor whose name starts with `codex`, else a
    /// direct parent named `node` (npm installs). Never a shell: nil when nothing matches.
    public func agentProcess(in ancestors: [ProcessInfoEntry], environment: [String: String]) -> AgentProcessRef? {
        if let entry = ancestors.first(where: { $0.name.lowercased().hasPrefix(Self.executableName) }) {
            return AgentProcessRef(entry)
        }
        if let parent = ancestors.first, parent.name == "node" { return AgentProcessRef(parent) }
        return nil
    }
}
