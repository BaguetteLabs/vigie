import AgentKit
import Foundation
import ModuleKit
import os

/// The AD-23 version gate (Stories 4.6 / 4.11 follow-up): each adapter's support is computed from
/// `detectVersion(context:)` before the first event is applied, and again when the `adapters` setting changes.
/// ``HookPipeline`` normalizes through `normalize(_:sentAt:support:)`, so an adapter whose support does not
/// `emitsEvents` contributes nothing. An `unsupported` version raises one `SETUP · AGENT` alert per adapter
/// (dedupe `support:<adapter id>`), resolved once the support is anything else; `notInstalled` raises none
/// (Settings › Agents shows it). A version that could not be read (`unknown`: the run failed or timed out) is no
/// verdict: events flow, no alert, and the check repeats with a growing delay until a version is read.
extension AgentsSessionsModule {
    /// The delays before the first retries of an `unknown` check; the last delay repeats ``versionRetryCap``.
    nonisolated static let versionRetryDelays: [Duration] = [.seconds(5), .seconds(15), .seconds(60)]
    /// The delay between retries once ``versionRetryDelays`` is used up.
    nonisolated static let versionRetryCap: Duration = .seconds(600)

    /// Detects every adapter's version, updates the pipeline gate and the support alerts. An adapter whose version
    /// stays `unknown` is checked again in the background.
    func refreshAdapterSupport() async {
        cancelVersionRetries()
        for adapter in adapters.adapters {
            guard !supportGateStopped else { return }
            let support = await checkSupport(of: adapter)
            // A refresh that was cancelled, or that finished after `stop()`, schedules nothing.
            guard !Task.isCancelled, !supportGateStopped else { return }
            if support == .unknown { scheduleVersionRetry(of: adapter) }
        }
    }

    /// One version check of one adapter, applied to the pipeline gate, `adapterSupport` and the alert.
    @discardableResult
    func checkSupport(of adapter: any AgentAdapter) async -> AdapterSupport {
        let context = adapterContexts[adapter.id] ?? fallbackAdapterContext(for: adapter)
        let version = await adapter.detectVersion(context: context)
        // The answer of a check that was cancelled, or that outlived `stop()`, is not applied.
        guard !Task.isCancelled, !supportGateStopped else { return adapterSupport[adapter.id] ?? .unknown }
        let support = adapter.support(for: version)
        pipeline?.setSupport(support, for: adapter.id)
        adapterSupport[adapter.id] = support
        updateSupportAlert(adapter, support: support)
        refreshTranscriptSources()
        return support
    }

    nonisolated static func versionRetryDelay(attempt: Int, schedule: [Duration]) -> Duration {
        attempt < schedule.count ? schedule[attempt] : versionRetryCap
    }

    /// Checks `adapter` again after each delay, off the main actor while it runs, until a version is read.
    func scheduleVersionRetry(of adapter: any AgentAdapter) {
        guard !supportGateStopped else { return }
        versionRetryTasks[adapter.id]?.cancel()
        let schedule = versionRetryDelays
        let sleep = retrySleep
        let generation = UUID()
        versionRetryGenerations[adapter.id] = generation
        versionRetryTasks[adapter.id] = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let delay = Self.versionRetryDelay(attempt: attempt, schedule: schedule)
                self?.log?.notice(
                    "\(adapter.id.rawValue, privacy: .public) CLI version unknown: retry in \(delay.components.seconds, privacy: .public)s"
                )
                do { try await sleep(delay) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let support = await self.checkSupport(of: adapter)
                // A newer task may own the entry by now: only the task that still holds it clears it.
                guard !Task.isCancelled else { return }
                if support != .unknown {
                    if self.versionRetryGenerations[adapter.id] == generation {
                        self.versionRetryTasks[adapter.id] = nil
                        self.versionRetryGenerations[adapter.id] = nil
                    }
                    return
                }
                attempt += 1
            }
        }
    }

    func cancelVersionRetries() {
        for task in versionRetryTasks.values { task.cancel() }
        versionRetryTasks.removeAll()
        versionRetryGenerations.removeAll()
    }

    /// A context for an adapter App assembly gave none: its declared defaults and this module's services.
    func fallbackAdapterContext(for adapter: any AgentAdapter) -> any AdapterContext {
        AdapterContextBox(
            settings: DefaultsReadOnlySettings(descriptors: adapter.settings),
            secrets: moduleSecrets ?? NoAdapterSecrets(),
            executables: moduleExecutables ?? NoAdapterExecutables(),
            http: URLSessionHTTPClient(), log: log ?? Logger(subsystem: "vigie", category: "agents.sessions"))
    }

    nonisolated static func supportDedupeKey(_ id: AgentID) -> String { "support:\(id.rawValue)" }

    func updateSupportAlert(_ adapter: any AgentAdapter, support: AdapterSupport) {
        guard case .unsupported(let version) = support else {
            supportAlerts.removeValue(forKey: adapter.id)?.resolve()
            return
        }
        guard supportAlerts[adapter.id] == nil, let notifier else { return }
        supportAlerts[adapter.id] = notifier.post(Self.unsupportedEvent(adapter, version: version))
        log?.notice("\(adapter.id.rawValue, privacy: .public) CLI version unsupported: events ignored")
    }

    func resolveAllSupportAlerts() {
        let open = supportAlerts.values
        supportAlerts.removeAll()
        for handle in open { handle.resolve() }
    }

    nonisolated static func unsupportedEvent(_ adapter: any AgentAdapter, version: AgentVersion) -> NotifierEvent {
        NotifierEvent(
            kind: setupProblemKind,
            severity: .warn,
            title: SessionRowText.format(
                "agentsSessions.support.unsupported.title", String(localized: adapter.name), version.display),
            body: string("agentsSessions.support.unsupported.body"),
            action: .openSettings(pane: settingsPane),
            dedupeKey: supportDedupeKey(adapter.id),
            category: string("agentsSessions.support.category"))
    }
}
