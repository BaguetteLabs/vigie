import AgentKit
import Foundation
import ModuleKit
import os

/// Keeps one session row per agent run when an adapter has two sources (Story 8.2): its hook events (Codex
/// `notify`) and the events it decodes from the agent's session files (the rollout files).
///
/// The rule, documented once:
/// - Transcript events are the truth for a session: they create it and carry working and done.
/// - A hook event whose session id is not one the transcript source reported (Codex `notify` `thread-id` may differ
///   from the rollout `session_id`) is attached to the transcript session with the same working folder and the most
///   recent activity, if that activity is at most ``window`` before the event. The match is remembered, so the next
///   hook event of that id needs no folder.
/// - A hook event that matches no transcript session (no folder, other folder, too old, transcript source not
///   running) is left as it is: it makes its own session, as before this story.
///
/// Source priority per session, for an agent with native hooks (Codex): hook events, then the transcript, then
/// `notify`. Concretely:
/// - A native hook event (`AgentAdapter.isNativeHook`) carries the agent's own session id, so it is never tied to a
///   transcript session by folder. Hook ids and rollout ids are assumed equal (documented, not live-verified); the
///   folder rule above stays as the safety net for `notify` only.
/// - One "turn done" per turn: once a native `turn.end` was seen for a session, a `turn.end` from `notify` or the
///   transcript for the same session within ``turnEndWindow`` is dropped. (The reducer would not make a second
///   done peek anyway while the session is still `done`; this also covers a `done` that expired in between.) A
///   native event that starts new work for the session lifts the rule.
///
/// A transcript session that Vigie did not see start (its file existed before launch) is known from its first event
/// after launch. Pure state behind a lock; no I/O.
final class TranscriptSessionLinker: Sendable {
    /// How long after a native `turn.end` another source's `turn.end` for the same session counts as the same one.
    static let turnEndWindow: TimeInterval = 30

    /// How long before a hook event a transcript session may have been active to take it over.
    static let window: TimeInterval = 30 * 60

    private struct Seen {
        var cwd: String?
        var lastAt: Date
    }

    private struct State {
        var sessions: [SessionKey: Seen] = [:]
        var aliases: [SessionKey: SessionKey] = [:]
        var active: Set<AgentID> = []
        /// The `at` of the last native `turn.end` per session, until native work starts again.
        var nativeTurnEnds: [SessionKey: Date] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Marks `agent` as fed by a transcript source and notes the sessions of its `events`.
    func record(_ events: [AgentEvent], agent: AgentID) {
        state.withLock { state in
            state.active.insert(agent)
            for event in events {
                let context = event.context
                let key = context.sessionKey
                var seen = state.sessions[key] ?? Seen(cwd: nil, lastAt: context.at)
                if let cwd = context.cwd { seen.cwd = cwd.path }
                seen.lastAt = max(seen.lastAt, context.at)
                state.sessions[key] = seen
            }
        }
    }

    /// The transcript source of `agent` stopped: its hook events pass through unchanged again.
    func forget(agent: AgentID) {
        state.withLock { state in
            state.active.remove(agent)
            state.sessions = state.sessions.filter { $0.key.agentID != agent }
            state.aliases = state.aliases.filter { $0.key.agentID != agent }
            state.nativeTurnEnds = state.nativeTurnEnds.filter { $0.key.agentID != agent }
        }
    }

    func forgetAll() { state.withLock { $0 = State() } }

    /// Notes the native `turn.end` of `events`, and lifts the rule for a session a native event puts to work again.
    private static func trackNative(_ events: [AgentEvent], in state: inout State) {
        for event in events {
            let key = event.context.sessionKey
            if case .turnEnd = event {
                state.nativeTurnEnds[key] = event.context.at
            } else {
                state.nativeTurnEnds[key] = nil
            }
        }
    }

    /// Drops each `turn.end` of `events` that repeats a native one (see the priority rule above).
    func dropRepeatedTurnEnds(_ events: [AgentEvent]) -> [AgentEvent] {
        state.withLock { state in
            events.filter { event in
                guard case .turnEnd = event, let native = state.nativeTurnEnds[event.context.sessionKey] else {
                    return true
                }
                return abs(event.context.at.timeIntervalSince(native)) > Self.turnEndWindow
            }
        }
    }

    /// `events` (hook events) with each session key tied to the transcript session it belongs to, per the rule above.
    /// `native`: they are the agent's native hook events, which keep their own session id and rank first.
    func relink(_ events: [AgentEvent], native: Bool = false) -> [AgentEvent] {
        if native {
            state.withLock { Self.trackNative(events, in: &$0) }
            return events
        }
        return dropRepeatedTurnEnds(relinkByFolder(events))
    }

    private func relinkByFolder(_ events: [AgentEvent]) -> [AgentEvent] {
        state.withLock { state in
            events.map { event in
                let context = event.context
                let key = context.sessionKey
                guard state.active.contains(key.agentID), state.sessions[key] == nil else { return event }
                if let target = state.aliases[key] { return event.replacingSessionKey(target) }
                guard let cwd = context.cwd?.path,
                    let target = state.sessions.filter({
                        $0.key.agentID == key.agentID && $0.value.cwd == cwd
                            && $0.value.lastAt >= context.at.addingTimeInterval(-Self.window)
                    }).max(by: {
                        ($0.value.lastAt, $1.key.description) < ($1.value.lastAt, $0.key.description)
                    })?.key
                else { return event }
                state.aliases[key] = target
                if let last = state.sessions[target]?.lastAt { state.sessions[target]?.lastAt = max(last, context.at) }
                return event.replacingSessionKey(target)
            }
        }
    }
}

extension AgentEvent {
    /// The same event for another session.
    func replacingSessionKey(_ key: SessionKey) -> AgentEvent {
        let old = context
        let context = AgentEventContext(
            sessionKey: key, cwd: old.cwd, projectDir: old.projectDir, tty: old.tty, terminal: old.terminal,
            agentProcess: old.agentProcess, at: old.at)
        return switch self {
        case .sessionStart(_, let model): .sessionStart(context, model: model)
        case .promptSubmit: .promptSubmit(context)
        case .toolStart(_, let tool): .toolStart(context, tool: tool)
        case .toolEnd(_, let tool): .toolEnd(context, tool: tool)
        case .subagentEnd: .subagentEnd(context)
        case .needsInput(_, let reason, let message): .needsInput(context, reason: reason, message: message)
        case .turnEnd(_, let tasks): .turnEnd(context, backgroundTasks: tasks)
        case .sessionError(_, let message): .sessionError(context, message: message)
        case .sessionEnd(_, let reason): .sessionEnd(context, reason: reason)
        }
    }
}

/// Starts and stops the transcript sources (Story 8.2, `TranscriptWatcher.events(home:now:)`).
extension AgentsSessionsModule {
    /// An adapter's transcript source runs only while the adapter is connected (`adapters` setting) and its CLI
    /// version lets events through (AD-23). Called after every version check and every `adapters` change; starting
    /// and stopping are idempotent.
    func refreshTranscriptSources() {
        guard !supportGateStopped, let settings else { return }
        let connected = settings.value("adapters", as: [String].self) ?? Self.defaultAdapters
        for adapter in adapters.adapters {
            let id = adapter.id
            let wanted = connected.contains(id.rawValue) && adapterSupport[id]?.emitsEvents == true
            if !wanted {
                stopTranscriptSource(id)
            } else if transcriptTasks[id] == nil, let watcher = adapter.transcriptWatcher,
                let stream = watcher.events(home: homeDirectory, now: transcriptClock)
            {
                transcriptTasks[id] = Task.detached { [weak self] in
                    for await batch in stream {
                        await self?.ingestTranscript(batch, agent: id)
                    }
                }
            }
        }
    }

    func stopTranscriptSource(_ id: AgentID) {
        guard let task = transcriptTasks.removeValue(forKey: id) else { return }
        task.cancel()
        transcriptLinker.forget(agent: id)
    }

    func stopAllTranscriptSources() {
        for task in transcriptTasks.values { task.cancel() }
        transcriptTasks.removeAll()
        transcriptLinker.forgetAll()
    }

    /// Applies one batch from a transcript source. A transcript can never show an approval prompt or an error
    /// (Codex rollouts: SPEC §8.3), so a `needs.input` or `session.error` from one is dropped here: the reducer
    /// never gets blocked or failed from a transcript.
    func ingestTranscript(_ batch: [AgentEvent], agent: AgentID) async {
        let events = batch.filter {
            switch $0 {
            case .needsInput, .sessionError: false
            default: true
            }
        }
        guard !events.isEmpty, transcriptTasks[agent] != nil else { return }
        transcriptLinker.record(events, agent: agent)
        let fresh = transcriptLinker.dropRepeatedTurnEnds(events)
        guard !fresh.isEmpty else { return }
        await refreshBranches(adding: fresh.compactMap { $0.context.cwd })
        let save = apply(fresh)
        if let save, let persister { await persister.write(save.sessions, generation: save.generation) }
        await resolveLaunchFolders()
    }
}
