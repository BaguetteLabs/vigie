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
    public var limitations: [LocalizedStringResource] {
        [
            L10n.resource("codex.limits.blocked"), L10n.resource("codex.limits.failed"),
            L10n.resource("codex.limits.reason"),
        ]
    }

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

    public func integrationPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        try notifyPlan(context: context, inputs: inputs).install()
    }

    public func removalPlan(context: any AdapterContext, inputs: IntegrationInputs) async throws -> [ConfigDiff] {
        try notifyPlan(context: context, inputs: inputs).remove()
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

public enum CodexAdapterError: Error, Equatable, Sendable, LocalizedError {
    /// `config.toml` is not text this adapter can read safely. Vigie never rewrites a file it cannot read.
    case invalidConfig(path: String)
    /// Another program already holds `notify`. Nothing was changed. `manualLine` is the `notify` line that runs
    /// both.
    case notifyConflict(program: String, manualLine: String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let path):
            String(
                format: String(localized: "codex.error.invalidConfig", bundle: .module),
                (path as NSString).abbreviatingWithTildeInPath)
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
