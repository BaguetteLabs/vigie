import Foundation
import ModuleKit
import Observation
import Wire
import os

/// The only reader and writer of `config.toml` and `local.toml` (AD-8).
///
/// Resolution per known key: `.local` keys come from `local.toml`, `.synced` keys from `config.toml`, else the
/// declared default. Both containing folders are watched (AD-12); edits apply live and observers hear only
/// about keys whose resolved value changed. A file with a TOML parse error keeps its last valid content.
///
/// Writes (`set`, `remove`) go through `TOMLPatcher` and `ConfigWriter`: one line changes, everything else in
/// the file stays byte-identical. Reloads and writes run one at a time, in call order.
@MainActor @Observable
public final class ConfigStore {
    /// Current problems in both files, sorted by file then key. Recomputed on every load.
    public private(set) var problems: [ConfigProblem] = []
    /// Conflicting versions of `config.toml` that were saved as copies (Story 16.4), oldest first, each reported
    /// once. The setup-problem reporter shows them.
    public private(set) var conflictNotices: [ConfigConflictNotice] = []
    /// Bumped whenever a resolved value changes; `value(_:as:)` reads it so SwiftUI views re-render.
    public private(set) var revision = 0
    /// True when ``start()`` created `config.toml` from the default file in this launch (a true first run), false
    /// when the file already existed. Read-only; onboarding uses it to tell template values from the user's own.
    public private(set) var didCreateConfigThisLaunch = false

    public nonisolated let environment: AppEnvironment
    /// The config folder in effect, shared with the services derived from it (Story 16.1). Moved only by
    /// ``relocate(to:)``.
    public nonisolated let location: ConfigFolderLocation
    /// `<config folder>/config.toml` (synced), in the folder in effect now.
    public nonisolated var configURL: URL { location.configFileURL }
    /// The config folder in effect (observable, for Settings › General › Config folder).
    public internal(set) var configFolderURL: URL
    /// `AppEnvironment.localConfigURL` (never synced).
    public nonisolated let localURL: URL

    nonisolated let shared: ConfigSharedState

    struct FileState {
        var data: Data?
        var document = ConfigDocument.empty
        var problem: ConfigProblem?
    }

    @ObservationIgnored let watcher: any DirectoryWatching
    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored let logger: Logger
    @ObservationIgnored var configFile = FileState()
    @ObservationIgnored var localFile = FileState()
    @ObservationIgnored private var loggedUnknownKeys: Set<String> = []
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored var isStarted = false
    @ObservationIgnored let writer = ConfigWriter()
    /// Reads both files: dataless iCloud files are not read but downloaded, the last good values kept (AD-12).
    /// Tests replace it with one on a fake status provider.
    @ObservationIgnored var fileReader = CoordinatedFileReader()
    /// While a file downloads from iCloud, a reload is retried this often (the watcher may not see the content
    /// land in a dataless file).
    @ObservationIgnored var pendingRetryInterval: Duration = .seconds(2)
    @ObservationIgnored private var pendingRetryTask: Task<Void, Never>?
    /// Files whose pending download was logged (once per wait).
    @ObservationIgnored private var loggedPending: Set<String> = []
    /// Finds the iCloud conflict versions of `config.toml` at each reload (Story 16.4). Tests replace it.
    @ObservationIgnored var conflictVersions: any ConfigConflictVersionProviding = SystemConfigConflictVersions()
    /// Names the conflict copies of a version without a date. Tests replace it.
    @ObservationIgnored var conflictClock: @Sendable () -> Date = { Date() }
    /// A failed conflict check, kept as a problem until a later check succeeds.
    @ObservationIgnored private var conflictProblem: ConfigProblem?
    /// Tests only: the file steps of a relocation (copy, remove), so a failing step can be injected.
    @ObservationIgnored var relocationFileSystem = ConfigRelocationFileSystem.standard
    /// Tests only: rewrites the patched text before verification.
    @ObservationIgnored var patchHook: (@Sendable (String) -> String)?

    public static let configFileName = AppEnvironment.configFileName

    /// - Parameters:
    ///   - environment: paths (AD-17); injected by the App.
    ///   - manifests: modules whose settings are known from the start (more via `register(manifest:)`).
    ///   - watcher: directory watcher; tests pass a `ManualDirectoryWatcher`.
    ///   - debounce: events within this window are coalesced into one reload.
    public init(
        environment: AppEnvironment,
        manifests: [ModuleManifest] = [],
        watcher: any DirectoryWatching = DispatchDirectoryWatcher(),
        debounce: Duration = .milliseconds(100)
    ) {
        self.environment = environment
        location = ConfigFolderLocation(folder: environment.configFolderURL)
        configFolderURL = environment.configFolderURL
        localURL = environment.localConfigURL
        var schema = ConfigSchema()
        for manifest in manifests { schema.register(manifest) }
        shared = ConfigSharedState(schema: schema)
        self.watcher = watcher
        self.debounce = debounce
        logger = Logger(subsystem: environment.bundleID, category: "config")
        recompute()
    }

    // MARK: - Schema

    public var schema: ConfigSchema { shared.read { $0.schema } }

    /// Makes a module's `enabled` key and settings known. Idempotent; re-resolves the loaded files.
    public func register(manifest: ModuleManifest) {
        let added = shared.update { $0.schema.register(manifest) }
        if added { recompute() }
    }

    /// Makes one agent integration's `local.toml` record keys known (Story 4.7). Idempotent.
    public func registerIntegration(_ adapterID: String) {
        let added = shared.update { $0.schema.registerIntegration(adapterID) }
        if added { recompute() }
    }

    /// Makes an agent adapter's declared settings known under `module` (Story 7.3). Idempotent.
    public func registerAdapter(_ adapterID: String, module: ModuleID, settings: [SettingDescriptor]) {
        let added = shared.update { $0.schema.registerAdapter(adapterID, module: module, settings: settings) }
        if added { recompute() }
    }

    /// Registers a template instance (Story 7.10: `account.<id>.<key>` of an adapter) before it is first
    /// written, so `set` accepts it. Idempotent; false when no template matches.
    @discardableResult
    public func concretize(_ path: ConfigKeyPath) -> Bool {
        let added = shared.update { $0.schema.concretize(path) }
        if added { recompute() }
        return added
    }

    /// Makes one external-credential consent key known (Story 7.3). Idempotent.
    public func registerConsent(_ descriptorID: String) {
        let added = shared.update { $0.schema.registerConsent(descriptorID) }
        if added { recompute() }
    }

    /// Makes one script file's confirmation and decline keys known (Story 12.3). Idempotent.
    public func registerScriptRecord(_ relativePath: String) {
        let added = shared.update { $0.schema.registerScriptRecord(relativePath) }
        if added { recompute() }
    }

    /// Makes one script file's `[scripts.sources]` keys known (Story 12.9). Idempotent.
    public func registerScriptSource(_ relativePath: String) {
        let added = shared.update { $0.schema.registerScriptSource(relativePath) }
        if added { recompute() }
    }

    /// Makes one script file's per-Mac `[scripts.enabled]` key known (Story 12.6). Idempotent.
    public func registerScriptEnabled(_ relativePath: String) {
        let added = shared.update { $0.schema.registerScriptEnabled(relativePath) }
        if added { recompute() }
    }

    /// Makes a script module's declared settings known under `[modules."<id>"]` (Story 12.6), replacing its
    /// previous registration. Idempotent.
    public func registerScriptSettings(_ id: ModuleID, settings: [SettingDescriptor]) {
        let changed = shared.update { $0.schema.registerScriptSettings(id, settings: settings) }
        if changed { recompute() }
    }

    /// Forgets a script module's settings (its file was removed or errored). Values stay in the file.
    public func unregisterScriptSettings(_ id: ModuleID) {
        let changed = shared.update { $0.schema.unregisterScriptSettings(id) }
        if changed { recompute() }
    }

    // MARK: - Lifecycle

    /// Creates missing files (`config.toml` with the commented SPEC §11 defaults, an empty `local.toml`),
    /// loads both and starts watching their folders.
    public func start() async {
        guard !isStarted else { return }
        isStarted = true
        if let problem = environment.configFolderRecordProblem {
            logger.error("\(problem, privacy: .public)")
        }
        let configURL = configURL
        let localURL = localURL
        let defaultText = Self.defaultConfigText
        let created = await Task.detached {
            Self.createMissingFiles(configURL: configURL, localURL: localURL, defaultText: defaultText)
        }.value
        for message in created { logger.info("\(message, privacy: .public)") }
        didCreateConfigThisLaunch = created.contains("Created \(configURL.lastPathComponent)")
        await reload()
        await migrateLegacyKeys()
        await migrateScopeChanges()
        armWatches()
    }

    /// `[general] prevent_idle_sleep` (Story 4.12) became `[modules."agents.sessions"] hold_idle_sleep` (Story 4.15).
    static let legacyPreventIdleSleep = ConfigKeyPath(["general", "prevent_idle_sleep"])
    /// Where `hold_idle_sleep` lived in `config.toml` before Story 16.4 made it machine-specific.
    static let holdIdleSleep = ConfigKeyPath(["modules", "agents.sessions", "hold_idle_sleep"])

    /// Moves `prevent_idle_sleep` to `hold_idle_sleep`, keeping the user's value, then removes the old key. A
    /// `hold_idle_sleep` already in the file wins and is not touched. Runs once per launch, after the first load;
    /// without the old key it does nothing. A failed write leaves both keys in place and is retried next launch.
    func migrateLegacyKeys() async {
        guard case .bool(let old)? = configFile.document.value(at: Self.legacyPreventIdleSleep) else { return }
        do {
            if configFile.document.value(at: Self.holdIdleSleep) == nil {
                try await write(Self.holdIdleSleep, value: .bool(old), local: false)
            }
            try await write(Self.legacyPreventIdleSleep, value: nil, local: false)
            logger.info("Migrated general.prevent_idle_sleep to modules.agents.sessions.hold_idle_sleep")
        } catch {
            logger.error("Could not migrate general.prevent_idle_sleep: \(String(describing: error), privacy: .public)")
        }
    }

    /// Keys that moved from `config.toml` to `local.toml` because they are machine-specific (Story 16.4 scope
    /// audit): `from` is the old synced path, `to` the `.local` path. Append only; never remove an entry.
    static let scopeMigrations: [(from: ConfigKeyPath, to: ConfigKeyPath)] = {
        let moved: [(ModuleID, String)] = [
            ("agents.sessions", "adapters"), ("agents.sessions", "hold_idle_sleep"), ("calendar", "calendars"),
        ]
        return moved.map { (.module($0.0, $0.1), .module($0.0, $0.1, scope: .local)) }
    }()

    /// Moves each ``scopeMigrations`` value from `config.toml` to `local.toml` once, then removes it from
    /// `config.toml`: the user's value is kept on this Mac, and no longer travels through iCloud. A value already
    /// in `local.toml` wins. A value that is not a plain scalar or list is left alone. A failed write leaves both
    /// files as they were for that key and is retried next launch.
    func migrateScopeChanges() async {
        for (from, to) in Self.scopeMigrations {
            guard let value = configFile.document.value(at: from) else { continue }
            guard let scalar = ConfigDifference.scalar(for: value) else { continue }
            do {
                if localFile.document.value(at: to) == nil {
                    try await write(to, value: scalar, local: true)
                }
                try await write(from, value: nil, local: false)
                logger.info("Moved \(from.description, privacy: .public) to local.toml (machine-specific)")
            } catch {
                logger.error(
                    "Could not move \(from.description, privacy: .public) to local.toml: \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    /// Watches the config folder (a symlinked folder is watched at its target, since opening it follows the link),
    /// the folder `config.toml` resolves to when the file itself is a symlink into another folder (a dotfiles
    /// checkout), and the `local.toml` folder (AD-12). Replaces every previous watch.
    func armWatches() {
        watcher.stopAll()
        let onChange: @MainActor () -> Void = { [weak self] in self?.scheduleReload() }
        let configName = configURL.lastPathComponent
        let localName = localURL.lastPathComponent
        var folders: [(URL, Set<String>)] = []
        func add(_ folder: URL, _ name: String) {
            let folder = folder.standardizedFileURL
            if let index = folders.firstIndex(where: { $0.0.path == folder.path }) {
                folders[index].1.insert(name)
            } else {
                folders.append((folder, [name]))
            }
        }
        // Opening a symlinked folder watches its target, so the folder itself needs no resolving.
        add(configURL.deletingLastPathComponent(), configName)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: configURL.path)) != nil {
            let resolvedFile = configURL.resolvingSymlinksInPath()
            add(resolvedFile.deletingLastPathComponent(), resolvedFile.lastPathComponent)
        }
        add(localURL.deletingLastPathComponent(), localName)
        for (folder, files) in folders {
            watcher.watch(folder, files: files.sorted(), handler: onChange)
        }
    }

    /// Stops watching and ends every observer stream.
    public func stop() {
        guard isStarted else { return }
        isStarted = false
        watcher.stopAll()
        debounceTask?.cancel()
        debounceTask = nil
        pendingRetryTask?.cancel()
        pendingRetryTask = nil
        shared.finishAll()
    }

    /// Re-reads both files now (also `vigie reload`). Unchanged files are not re-parsed.
    public func reload() async {
        await serialized { await self.performReload() }
    }

    /// Runs `operation` after every reload or write already queued, before any queued later.
    func serialized<T: Sendable>(_ operation: @escaping @MainActor () async -> T) async -> T {
        let previous = reloadTask
        let task = Task {
            await previous?.value
            return await operation()
        }
        reloadTask = Task { _ = await task.value }
        return await task.value
    }

    /// Waits for a reload scheduled by a watcher event (tests).
    func waitForScheduledReload() async {
        await debounceTask?.value
    }

    private func scheduleReload() {
        guard debounceTask == nil else { return }
        let debounce = debounce
        debounceTask = Task {
            try? await Task.sleep(for: debounce)
            self.debounceTask = nil
            guard self.isStarted else { return }
            await self.reload()
        }
    }

    // MARK: - Reading

    /// The resolved value of a known key as `T`, or nil when the key is unknown, has no value, or is of
    /// another type. Durations read as `Duration`, lists as `[String]`, paths as `String` or `URL`.
    public func value<T: SettingValue>(_ key: ConfigKeyPath, as type: T.Type) -> T? {
        _ = revision
        return shared.value(at: key)?.typed(as: type)
    }

    /// The resolved value of a known key, untyped.
    public func resolvedValue(_ key: ConfigKeyPath) -> ConfigResolvedValue? {
        _ = revision
        return shared.value(at: key)
    }

    /// The file a raw read looks in.
    public enum RawLocation: Sendable {
        /// `local.toml` first, then `config.toml` (the precedence of `.local` keys over synced ones).
        case merged
        /// `config.toml` only.
        case synced
        /// `local.toml` only.
        case local
    }

    /// The parsed value at `path`, schema or not, from the last valid content of the files. For tables the
    /// schema does not know (`[executables]`, `[modules."<id>".notify]`); known keys read through `value(_:as:)`.
    public func rawValue(at path: ConfigKeyPath, in location: RawLocation = .merged) -> ConfigValue? {
        _ = revision
        switch location {
        case .merged: return localFile.document.value(at: path) ?? configFile.document.value(at: path)
        case .synced: return configFile.document.value(at: path)
        case .local: return localFile.document.value(at: path)
        }
    }

    /// The table at `path`, or nil when absent or not a table. `.merged` combines both files key by key,
    /// `local.toml` winning.
    public func rawTable(at path: ConfigKeyPath, in location: RawLocation = .merged) -> [String: ConfigValue]? {
        guard location == .merged else {
            guard case .table(let table) = rawValue(at: path, in: location) else { return nil }
            return table
        }
        let synced = rawTable(at: path, in: .synced)
        let local = rawTable(at: path, in: .local)
        guard synced != nil || local != nil else { return nil }
        return (synced ?? [:]).merging(local ?? [:]) { _, localValue in localValue }
    }

    /// `modules."<id>".enabled` from `config.toml`, or nil when absent (or invalid).
    public func isModuleEnabled(_ id: ModuleID) -> Bool? {
        shared.read { $0.enabled[id] }
    }

    /// Yields each time `key`'s resolved value changes.
    public func observe(_ key: ConfigKeyPath) -> AsyncStream<Void> {
        shared.observe(key).stream
    }

    /// Each element is the set of keys that changed in one load: schema keys whose resolved value changed, plus
    /// every raw leaf path (arrays are leaves) whose value differs in either file, including tables the schema
    /// does not know (`[executables]`, `[modules."<id>".notify]`). One stream per access.
    public var changes: AsyncStream<Set<ConfigKeyPath>> {
        shared.subscribeChanges()
    }

    // MARK: - Writing

    /// Writes `value` for a known key into the file its scope names (`.local` → `local.toml`, else
    /// `config.toml`), then applies it at once: observers of the key hear about it without waiting for the
    /// watcher, and the watcher's event for this write is ignored (same bytes).
    ///
    /// For a `hotkey` or `path` setting, `.none` writes `""` (no shortcut, no path).
    /// - Throws: `ConfigError.unknownSetting`, `.secretKey` (a `secret` setting: Keychain only, AD-9), `.invalidValue` (wrong type or out of range; nothing written),
    ///   `.unsupportedLocation` (the key is in an inline table or array of tables), `.fileUnavailable`,
    ///   `.fileHasErrors` (fix the TOML error first), `.verificationFailed`, `.writeFailed`. The file is
    ///   untouched on any error.
    public func set(_ path: ConfigKeyPath, to value: ConfigResolvedValue) async throws(ConfigError) {
        concretize(path)
        guard let entry = schema.entries[path] else { throw .unknownSetting(path.description) }
        if case .secret = entry.descriptor.kind { throw .secretKey(path.description) }
        let scalar = try Self.scalar(for: value, kind: entry.descriptor.kind, key: path.description)
        try await write(path, value: scalar, local: entry.scope == .local)
    }

    /// Removes a known key from its file, so its default applies again ("reset to default"). Removing a key
    /// that is not in the file changes nothing. Throws as `set` does.
    public func remove(_ path: ConfigKeyPath) async throws(ConfigError) {
        concretize(path)
        guard let entry = schema.entries[path] else { throw .unknownSetting(path.description) }
        if case .secret = entry.descriptor.kind { throw .secretKey(path.description) }
        try await write(path, value: nil, local: entry.scope == .local)
    }

    private func write(_ path: ConfigKeyPath, value: TOMLScalar?, local: Bool) async throws(ConfigError) {
        let url = local ? localURL : configURL
        let writer = writer
        let hook = patchHook
        let result: Result<ConfigWriteResult, ConfigError> = await serialized {
            do throws(ConfigError) {
                let written = try await writer.write(path, value: value, to: url, hook: hook)
                return .success(written)
            } catch {
                return .failure(error)
            }
        }
        switch result {
        case .success(let written):
            if written.wrote {
                logger.info("Wrote \(path.description, privacy: .public) to \(url.lastPathComponent, privacy: .public)")
            }
            let state = FileState(data: written.data, document: written.document, problem: nil)
            if local { localFile = state } else { configFile = state }
            recompute()
        case .failure(let error):
            logger.error(
                "Could not write \(path.description, privacy: .public): \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// The TOML value to write for `value`, validated against `kind` like a value read from the file.
    static func scalar(for value: ConfigResolvedValue, kind: SettingKind, key: String) throws(ConfigError)
        -> TOMLScalar
    {
        let scalar: TOMLScalar
        switch (value, kind) {
        case (.none, .hotkey), (.none, .path): scalar = .string("")
        case (.none, _): throw .invalidValue(key: key, reason: "a value is required")
        case (.duration(let duration), .duration): scalar = .duration(duration)
        case (.duration, _): throw .invalidValue(key: key, reason: "not a duration setting")
        case (.bool(let bool), _): scalar = .bool(bool)
        case (.int(let int), .double): scalar = .double(Double(int))
        case (.int(let int), _): scalar = .int(int)
        case (.double(let double), _): scalar = .double(double)
        case (.string(let string), _): scalar = .string(string)
        case (.strings(let strings), _): scalar = .array(strings.map(TOMLScalar.string))
        }
        if case .failure(let failure) = ConfigResolvedValue.coerce(scalar.configValue, to: kind) {
            throw .invalidValue(key: key, reason: failure.message)
        }
        return scalar
    }

    // MARK: - Default file

    /// The commented SPEC §11 default written to a fresh config folder.
    public nonisolated static var defaultConfigText: String? {
        let url =
            Bundle.module.url(forResource: "default-config", withExtension: "toml", subdirectory: "Config")
            ?? Bundle.module.url(forResource: "default-config", withExtension: "toml")
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    nonisolated static let localHeader = """
        # Vigie machine-specific settings (never synced). Same tables as config.toml, for the keys it marks "local".

        """

    nonisolated static func createMissingFiles(configURL: URL, localURL: URL, defaultText: String?)
        -> [String]
    {
        var messages: [String] = []
        let fm = FileManager.default
        func create(_ url: URL, _ text: String) {
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
                messages.append("Created \(url.lastPathComponent)")
            } catch {
                messages.append("Could not create \(url.lastPathComponent): \(error)")
            }
        }
        if !fm.fileExists(atPath: configURL.path) {
            if let defaultText {
                create(configURL, defaultText)
            } else {
                messages.append("Default config resource missing; \(configURL.lastPathComponent) not created")
            }
        }
        if !fm.fileExists(atPath: localURL.path) {
            create(localURL, localHeader)
        }
        return messages
    }

    // MARK: - Loading

    func performReload() async {
        await checkConflicts()
        let reader = fileReader
        async let configRead = reader.readResult(configURL)
        async let localRead = reader.readResult(localURL)
        let (configResult, localResult) = await (configRead, localRead)
        if configResult == .pending || localResult == .pending { schedulePendingRetry() }
        let oldConfig = configFile.document
        let oldLocal = localFile.document
        let configChanged = ingest(configResult, into: &configFile, url: configURL)
        let localChanged = ingest(localResult, into: &localFile, url: localURL)
        guard configChanged || localChanged else { return }
        let rawChanged = Self.changedLeafPaths(oldConfig, configFile.document)
            .union(Self.changedLeafPaths(oldLocal, localFile.document))
        recompute(rawChanged: rawChanged)
    }

    /// Saves the conflict versions of `config.toml` as dated copies and settles them, off the main actor. The file
    /// in use is never changed, so an invalid current file keeps the last valid values. A failure leaves the
    /// versions unresolved and shows a setup problem until a later check works.
    private func checkConflicts() async {
        let url = configURL
        let provider = conflictVersions
        let now = conflictClock()
        let outcome = await Task.detached {
            ConfigConflictResolver.resolve(configURL: url, provider: provider, now: now)
        }.value
        switch outcome {
        case .none:
            guard conflictProblem != nil else { return }
            conflictProblem = nil
            recompute()
        case .saved(let copies):
            logger.notice(
                "Saved \(copies.count, privacy: .public) conflicting version(s) of \(url.lastPathComponent, privacy: .public) next to it"
            )
            conflictNotices += copies.map { ConfigConflictNotice(copy: $0) }
            if conflictProblem != nil {
                conflictProblem = nil
                recompute()
            }
        case .failed(let reason):
            logger.error(
                "Could not save conflicting versions of \(url.lastPathComponent, privacy: .public): \(reason, privacy: .public); leaving them unresolved"
            )
            let problem = ConfigProblem(
                kind: .conflictCopyFailed, path: url, key: nil,
                message: "\(url.lastPathComponent) has conflicting versions that could not be saved: \(reason)")
            guard problem != conflictProblem else { return }
            conflictProblem = problem
            recompute()
        }
    }

    /// Reloads again after ``pendingRetryInterval`` while a file is still downloading from iCloud.
    private func schedulePendingRetry() {
        guard isStarted, pendingRetryTask == nil else { return }
        let interval = pendingRetryInterval
        pendingRetryTask = Task {
            try? await Task.sleep(for: interval)
            self.pendingRetryTask = nil
            guard self.isStarted, !Task.isCancelled else { return }
            await self.reload()
        }
    }

    /// Leaf paths whose value differs between two parses of one file (added, removed or changed).
    static func changedLeafPaths(_ old: ConfigDocument, _ new: ConfigDocument) -> Set<ConfigKeyPath> {
        guard old != new else { return [] }
        let paths = Set(old.leafPaths()).union(new.leafPaths())
        return paths.filter { old.value(at: $0) != new.value(at: $0) }
    }

    /// Applies one read to a file's state; returns whether anything changed.
    private func ingest(_ read: CoordinatedRead, into state: inout FileState, url: URL) -> Bool {
        let name = url.lastPathComponent
        if read != .pending { loggedPending.remove(url.path) }
        switch read {
        case .data(let data):
            guard data != state.data else { return false }
            state.data = data
            guard let text = String(data: data, encoding: .utf8) else {
                state.problem = ConfigProblem(
                    kind: .invalidFile(line: nil), path: url, key: nil, message: "\(name) is not valid UTF-8")
                logger.error("\(name, privacy: .public) is not valid UTF-8; keeping the last valid config")
                return true
            }
            do {
                state.document = try ConfigDocument.parse(text)
                state.problem = nil
            } catch {
                let line = error.line.map { " at line \($0)" } ?? ""
                state.problem = ConfigProblem(
                    kind: .invalidFile(line: error.line), path: url, key: nil,
                    message: "\(name): TOML parse error\(line): \(error.message)")
                logger.error(
                    "\(name, privacy: .public) has a TOML error\(line, privacy: .public): \(error.message, privacy: .public); keeping the last valid config"
                )
            }
            return true
        case .missing:
            if state.data != nil {
                logger.notice("\(name, privacy: .public) is missing; keeping the last values")
            }
            return false
        case .pending:
            if loggedPending.insert(url.path).inserted {
                logger.info("\(name, privacy: .public) is downloading from iCloud; keeping the last values")
            }
            return false
        case .failed(let reason):
            state.data = nil
            state.problem = ConfigProblem(
                kind: .invalidFile(line: nil), path: url, key: nil, message: "\(name) is unreadable: \(reason)")
            logger.error("\(name, privacy: .public) is unreadable: \(reason, privacy: .public)")
            return true
        }
    }

    /// Re-resolves every key from the current documents, publishes problems and notifies observers of
    /// changed values. Keys that were not known before (just registered) are not reported as changed.
    /// `rawChanged`: leaf paths whose parsed value changed in this load; reported on `changes` and bump
    /// `revision` even when no schema key changed.
    func recompute(rawChanged: Set<ConfigKeyPath> = []) {
        // Template instances the files hold (Story 7.10: one table per Account) become known keys first.
        let documents = [configFile.document, localFile.document]
        shared.update { _ = $0.schema.expandTemplates(in: documents) }
        let schema = shared.read { $0.schema }
        let resolution = ConfigResolver.resolve(
            schema: schema, config: configFile.document, local: localFile.document,
            configURL: configURL, localURL: localURL)
        let (oldValues, oldEnabled) = shared.update { snapshot in
            defer {
                snapshot.values = resolution.values
                snapshot.enabled = resolution.enabled
            }
            return (snapshot.values, snapshot.enabled)
        }
        // Schema keys are reported by resolved value only (an edit that resolves to the same value is silent).
        var changed = rawChanged.filter { schema.entries[$0] == nil }
        for (path, value) in resolution.values {
            if let old = oldValues[path], old != value { changed.insert(path) }
        }
        let enablement = Set(oldEnabled.keys).union(resolution.enabled.keys)
            .filter { oldEnabled[$0] != resolution.enabled[$0] }
            .sorted()

        let newProblems =
            [configFile.problem, localFile.problem, conflictProblem].compactMap { $0 } + resolution.problems
        let previousIDs = Set(problems.map(\.id))
        for problem in newProblems where !previousIDs.contains(problem.id) {
            switch problem.kind {
            case .unknownKey:
                if loggedUnknownKeys.insert(problem.id).inserted {
                    logger.info(
                        "\(problem.message, privacy: .public) (\(problem.path.lastPathComponent, privacy: .public))")
                }
            case .invalidValue, .wrongFile:
                logger.error(
                    "\(problem.message, privacy: .public) (\(problem.path.lastPathComponent, privacy: .public))")
            case .invalidFile, .conflictCopyFailed:
                break  // logged when read or checked
            }
        }
        if newProblems != problems { problems = newProblems }
        if !changed.isEmpty || !enablement.isEmpty { revision += 1 }
        shared.notify(changed: changed, enablement: enablement)
    }
}
