import AgentKit
import Foundation

/// The Codex CLI adapter (SPEC §8.3, FR83, AD-23). Tier 1 through the single `notify` program of
/// `~/.codex/config.toml`, which Codex runs with one JSON argument at the end of each turn. Version-gated by
/// `supportMatrix`. Transcript watching and usage come in Stories 8.2 and 8.3.
public struct CodexAdapter: AgentAdapter {
    public static let agentID: AgentID = "codex"
    /// The executable name resolved through `ExecutableResolver` when the `executable` setting is unset.
    public static let executableName = "codex"
    /// How long `codex --version` may take before the version counts as unreadable.
    public static let versionTimeout: Duration = .seconds(10)

    /// Fixture-tested Codex CLI versions (AD-23). Every tested range's upper bound has a folder under
    /// `Tests/Fixtures/<version>/` (checked by `FixtureCatalogTests`). A newer patch of a tested `major.minor` is
    /// `assumed`; any other version is `unsupported` (no events).
    public static let supportMatrix = VersionSupportMatrix(
        testedRanges: [AgentVersion.Semver(0, 167, 0)...AgentVersion.Semver(0, 167, 0)],
        assumesNewerPatches: true)

    /// Setting keys at `[modules."agents.sessions".adapter.codex]` (SPEC §11).
    public enum SettingKey {
        /// Absolute path (or `~/…`) of the `codex` executable; unset → resolved by name. Local (per Mac).
        public static let executable = "executable"
        /// What Connect does when another program already holds `notify`: ``NotifyConflict``.
        public static let notifyConflict = "notify_conflict"
        /// Usage sources (SPEC §11): `local` (token counts from the rollout files) and `plan` (rate-limit windows
        /// from the same files, Story 8.3). Synced.
        public static let usageProviders = "usage_providers"
    }

    /// `usage_providers` entries, as for Claude Code.
    public enum UsageSource {
        public static let local = "local"
        public static let plan = "plan"
    }

    /// `notify_conflict` values (A71).
    public enum NotifyConflict: String, CaseIterable, Sendable {
        /// Change nothing and explain (default).
        case ask
        /// Plan the wrapper that runs the other program first, then Vigie.
        case runBoth = "run_both"
    }

    private let runner: any ProcessRunner
    private let fileReader: any ConfigFileReader
    private let rolloutFiles: any RolloutFileSystem
    private let homeDirectory: URL
    private let now: @Sendable () -> Date

    public init(
        runner: any ProcessRunner = SystemProcessRunner(),
        fileReader: any ConfigFileReader = FileSystemConfigFileReader(),
        rolloutFiles: any RolloutFileSystem = DiskRolloutFileSystem(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.runner = runner
        self.fileReader = fileReader
        self.rolloutFiles = rolloutFiles
        self.homeDirectory = homeDirectory
        self.now = now
    }

    public var id: AgentID { Self.agentID }

    public var name: LocalizedStringResource { L10n.resource("codex.adapter.name") }

    /// `notify` and the rollout files: no `needs.input` and no `session.error` (see ``limitations``).
    public var capabilities: Set<AgentCapability> { [.hooks, .transcriptWatch, .logReader, .usage] }

    /// Story 8.3: token counts from the rollout files (`local` source). The price table has no Codex model, so the
    /// cost stays unpriced.
    public var logReader: (any AgentLogReader)? {
        CodexLogReader(sessionsRoot: Self.sessionsURL(home: homeDirectory), fileSystem: rolloutFiles, now: now)
    }

    /// Story 8.3: plan windows from the same files (`plan` source), no credential and no network.
    public var usageProvider: (any UsageProvider)? {
        CodexUsageProvider(sessionsRoot: Self.sessionsURL(home: homeDirectory), fileSystem: rolloutFiles, now: now)
    }

    /// Story 8.2: the rollout files, tailed by `CodexRolloutTailer` (`CodexTranscriptWatcher`).
    public var transcriptWatcher: (any TranscriptWatcher)? { CodexTranscriptWatcher(fileSystem: rolloutFiles) }

    /// Story 8.2: neither `notify` nor the rollout files can show a pending approval or an error, so no Codex
    /// session is ever blocked or failed. Native `PermissionRequest` hooks could show blocked; they are not used yet.
    ///
    /// With Vigie's native hooks installed (documented, not live-verified), `PermissionRequest` shows blocked, for
    /// approval prompts only; the other lines stay.
    public var limitations: [LocalizedStringResource] {
        if hooksInstalled {
            return [L10n.resource("codex.limits.blockedApprovalOnly"), L10n.resource("codex.limits.failed")]
        }
        return [
            L10n.resource("codex.limits.blocked"), L10n.resource("codex.limits.failed"),
            L10n.resource("codex.limits.reason"),
        ]
    }

    /// Codex skips hooks it was not told to trust: the user reviews them with `/hooks` in the CLI. Vigie cannot do
    /// that for them, so Settings and the install result say so.
    public var integrationNotes: [LocalizedStringResource] { [L10n.resource("codex.note.reviewHooks")] }

    /// True when `hooks.json` or `config.toml` holds a Vigie hook command for Codex (any build's CLI path).
    var hooksInstalled: Bool {
        let codex = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        func text(_ name: String) -> String? {
            (try? fileReader.read(codex.appendingPathComponent(name))).flatMap { $0 }
                .map { String(decoding: $0, as: UTF8.self) }
        }
        return CodexHooksPlan.hasVigieHooks(hooksText: text("hooks.json"), configText: text("config.toml"))
    }

    public func isNativeHook(_ hook: HookPayload) -> Bool { hook.raw["hook_event_name"] != nil }

    public var settings: [SettingDescriptor] {
        [
            SettingDescriptor(
                key: SettingKey.executable, label: L10n.resource("codex.settings.executable.label"),
                kind: .path(default: nil), scope: .local, help: L10n.resource("codex.settings.executable.help")),
            SettingDescriptor(
                key: SettingKey.notifyConflict, label: L10n.resource("codex.settings.notifyConflict.label"),
                kind: .enumeration(
                    options: NotifyConflict.allCases.map(\.rawValue), default: NotifyConflict.ask.rawValue),
                help: L10n.resource("codex.settings.notifyConflict.help")),
            SettingDescriptor(
                key: SettingKey.usageProviders, label: L10n.resource("codex.settings.usageProviders.label"),
                kind: .list(of: .string, default: [UsageSource.local]),
                help: L10n.resource("codex.settings.usageProviders.help")),
        ]
    }

    // MARK: Version gate (AD-23)

    /// Resolves `codex` and runs `<path> --version` off the main actor with a ``versionTimeout``. nil when the CLI
    /// is not found; a CLI that fails or times out reports an empty version, which `support(for:)` classifies
    /// `unknown` (not `unsupported`: the module retries). Output such as `codex-cli 0.167.0`.
    public func detectVersion(context: any AdapterContext) async -> AgentVersion? {
        guard let url = await executableURL(context: context) else { return nil }
        do {
            let output = try await runner.run(
                executableURL: url, arguments: ["--version"], timeout: Self.versionTimeout)
            return AgentVersion(raw: output)
        } catch {
            context.log.error("codex --version failed: \(String(describing: error), privacy: .public)")
            return AgentVersion(raw: "")
        }
    }

    public func support(for version: AgentVersion?) -> AdapterSupport {
        Self.supportMatrix.support(for: version)
    }

    func executableURL(context: any AdapterContext) async -> URL? {
        if let configured = context.settings.value(SettingKey.executable, as: String.self)?
            .trimmingCharacters(in: .whitespaces), !configured.isEmpty
        {
            let expanded = (configured as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: expanded)
        }
        return await context.executables.resolve(Self.executableName)
    }

    // MARK: Integration (AD-22)

    /// The `notify` edit (as before the hooks) plus Vigie's native hooks (documented, not live-verified).
    ///
    /// Source priority per session is hooks, then the rollout files, then `notify` (`TranscriptSources.swift`).
    /// Hooks do not need `notify`, so another program holding it (`notify_conflict = "ask"`) no longer stops the
    /// install: the `notify` edit is skipped and the hooks go in. An unreadable `config.toml` or `hooks.json`, hooks
    /// in both files, or an inline hooks form Vigie cannot append to, still stop everything.
    ///
    /// The `config.toml` diff comes first. When the hooks go into `config.toml` too, both edits are one diff.
    public func integrationPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        let hooks = hooksPlan(inputs: inputs)
        let target = try hooks.target()
        var notify: [ConfigDiff]
        do {
            notify = try notifyIntegrationPlan(context: context, inputs: inputs)
        } catch CodexAdapterError.notifyConflict {
            notify = []
        }
        switch target {
        case .json:
            return notify + (try hooks.jsonInstall().map { [$0] } ?? [])
        case .toml:
            let config = try hooks.readConfig()
            let base = notify.first
            let result = try hooks.tomlInstalling(into: base?.newText ?? config.text)
            guard result.added > 0 else { return notify }
            let summary = [base?.summary, hooks.installSummary(result.added, hooks.configURL)]
                .compactMap { $0 }.joined(separator: "\n")
            return [hooks.tomlDiff(old: config, newText: result.text, summary: summary)]
        }
    }

    public func removalPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        let hooks = hooksPlan(inputs: inputs)
        let notify = try notifyRemovalPlan(context: context, inputs: inputs)
        let config = try hooks.readConfig()
        let base = notify.first
        let stripped = hooks.tomlRemoving(from: base?.newText ?? config.text)
        var diffs: [ConfigDiff] = []
        if stripped.removed > 0 {
            let summary = [base?.summary, hooks.removeSummary(hooks.configURL)].compactMap { $0 }
                .joined(separator: "\n")
            diffs.append(hooks.tomlDiff(old: config, newText: stripped.text, summary: summary))
        } else {
            diffs += notify
        }
        if let json = try hooks.jsonRemove() { diffs.append(json) }
        return diffs
    }

    /// The `notify` part alone (Story 8.1).
    func notifyIntegrationPlan(context: any AdapterContext, inputs: IntegrationInputs) throws -> [ConfigDiff] {
        try notifyPlan(context: context, inputs: inputs).install()
    }

    func notifyRemovalPlan(context: any AdapterContext, inputs: IntegrationInputs) throws -> [ConfigDiff] {
        try notifyPlan(context: context, inputs: inputs).remove()
    }

    /// `~/.codex/hooks.json`. Like ``configURL(inputs:)``, it does not honor `CODEX_HOME` yet.
    static func hooksURL(inputs: IntegrationInputs) -> URL {
        inputs.homeDirectory.appendingPathComponent(".codex/hooks.json")
    }

    private func hooksPlan(inputs: IntegrationInputs) -> CodexHooksPlan {
        CodexHooksPlan(
            configURL: Self.configURL(inputs: inputs), hooksURL: Self.hooksURL(inputs: inputs),
            command: inputs.hookCommand(for: Self.agentID), reader: fileReader)
    }

    /// `~/.codex/config.toml`.
    static func configURL(inputs: IntegrationInputs) -> URL {
        inputs.homeDirectory.appendingPathComponent(".codex/config.toml")
    }

    /// `~/.codex/sessions`: where Codex writes its rollout files (`YYYY/MM/DD/rollout-*.jsonl`). Like
    /// ``configURL(inputs:)``, it does not honor `CODEX_HOME` yet.
    public static func sessionsURL(home: URL) -> URL {
        home.appendingPathComponent(".codex/sessions", isDirectory: true)
    }

    private func notifyPlan(context: any AdapterContext, inputs: IntegrationInputs) -> CodexNotifyPlan {
        let raw = context.settings.value(SettingKey.notifyConflict, as: String.self) ?? NotifyConflict.ask.rawValue
        return CodexNotifyPlan(
            configURL: Self.configURL(inputs: inputs), cliPath: inputs.cliPath,
            runBoth: NotifyConflict(rawValue: raw) == .runBoth, reader: fileReader)
    }
}

public enum CodexAdapterError: Error, Equatable, Sendable, LocalizedError, IntegrationConflictError {
    /// `config.toml` is not text this adapter can read safely. Vigie never rewrites a file it cannot read.
    case invalidConfig(path: String)
    /// Another program already holds `notify`. Nothing was changed. `manualLine` is the `notify` line that runs
    /// both.
    case notifyConflict(program: String, manualLine: String)
    /// The hooks file, or the hooks in `config.toml`, are in a form Vigie cannot edit safely.
    case invalidHooks(path: String)
    /// Hooks are defined in `hooks.json` and in `config.toml`: Codex wants one place. Nothing was changed.
    case hooksInTwoPlaces(first: String, second: String)

    public var explanation: String { errorDescription ?? "" }

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let path):
            String(
                format: String(localized: "codex.error.invalidConfig", bundle: .module),
                (path as NSString).abbreviatingWithTildeInPath)
        case .invalidHooks(let path):
            String(
                format: String(localized: "codex.error.invalidHooks", bundle: .module),
                (path as NSString).abbreviatingWithTildeInPath)
        case .hooksInTwoPlaces(let first, let second):
            String(
                format: String(localized: "codex.error.hooksInTwoPlaces", bundle: .module),
                (first as NSString).abbreviatingWithTildeInPath, (second as NSString).abbreviatingWithTildeInPath)
        case .notifyConflict(let program, let manualLine):
            String(format: String(localized: "codex.error.notifyConflict", bundle: .module), program, manualLine)
        }
    }
}

enum L10n {
    static func resource(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, bundle: .atURL(Bundle.module.bundleURL))
    }
}
