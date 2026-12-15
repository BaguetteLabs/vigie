import AgentKit
import Foundation

/// The Codex adapter's tier-2 source (SPEC §8.3, Story 8.2): `~/.codex/sessions` rollout files, followed by a
/// ``CodexRolloutTailer``. `agents.sessions` calls ``events(home:now:)`` while Codex is connected and supported;
/// the events join the hook events in the same reducer (AD-5). Rollouts never give `needs.input` or
/// `session.error`.
public struct CodexTranscriptWatcher: TranscriptWatcher {
    private let fileSystem: any RolloutFileSystem
    private let limits: CodexRolloutTailer.Limits

    public init(fileSystem: any RolloutFileSystem, limits: CodexRolloutTailer.Limits = CodexRolloutTailer.Limits()) {
        self.fileSystem = fileSystem
        self.limits = limits
    }

    /// Codex has no single transcript path to follow: the rollout files are found under the sessions folder
    /// (``events(home:now:)``). This stream is empty and ends at once.
    public func watch(path: URL) -> AsyncStream<TranscriptLine> {
        AsyncStream { $0.finish() }
    }

    public func events(home: URL, now: @escaping @Sendable () -> Date) -> AsyncStream<[AgentEvent]>? {
        CodexRolloutTailer(root: CodexAdapter.sessionsURL(home: home), fileSystem: fileSystem, limits: limits)
            .events(now: now)
    }
}
