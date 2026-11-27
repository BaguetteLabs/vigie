import AgentKit
import Foundation

extension CodexAdapter {
    /// The one `notify` event type Codex emits (docs: "currently only `agent-turn-complete`").
    static let turnCompleteType = "agent-turn-complete"

    /// Pure (SPEC §7.1). The `notify` payload (JSON argument, kebab-case keys) → events:
    /// - `type == "agent-turn-complete"` with a non-empty `thread-id` → `turn.end` (the session is `thread-id`)
    /// - any other `type`, a payload that is not an object (garbled argument), or no `thread-id` → `[]`
    ///
    /// `notify` carries no start, prompt, tool, blocked or error event, and the text fields (`input-messages`,
    /// `last-assistant-message`) are never read.
    public func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] {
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
