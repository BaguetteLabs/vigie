import Foundation
import ModuleKit
import Wire

/// What reading a config file for sync found.
public enum ConfigFileRead: Sendable, Equatable {
    case document(ConfigDocument)
    case missing
    /// An iCloud item not downloaded yet (its download was started).
    case pending
    /// Unreadable, not UTF-8, or a TOML error.
    case invalid
}

extension ConfigStore {
    /// Reads and parses the config file at `url` (any folder, never watched or applied) off the main actor, through
    /// the coordinated reader (AD-12). Sync compares two files with it before adopting one (Story 16.4).
    public func readConfigDocument(at url: URL) async -> ConfigFileRead {
        switch await fileReader.readResult(url) {
        case .missing: return .missing
        case .pending: return .pending
        case .failed: return .invalid
        case .data(let data):
            guard let text = String(validating: data, as: UTF8.self),
                let document = try? ConfigDocument.parse(ConfigWriter.droppingBOM(text))
            else { return .invalid }
            return .document(document)
        }
    }

    /// The bytes of the config file at `url`, or nil when it is missing, pending or unreadable.
    public func readConfigData(at url: URL) async -> Data? {
        if case .data(let data) = await fileReader.readResult(url) { return data }
        return nil
    }

    /// The key is machine-specific: a `.local` setting, or inside a module's `local` table. Never synced.
    public func isMachineSpecific(_ path: ConfigKeyPath) -> Bool {
        if let entry = schema.entries[path] { return entry.scope == .local }
        let segments = path.segments
        return segments.count >= 3 && segments[0] == "modules" && segments[2] == "local"
    }

    /// The key is a `secret` setting or its name says it holds one.
    public func isSensitive(_ path: ConfigKeyPath) -> Bool {
        if case .secret? = schema.entries[path]?.descriptor.kind { return true }
        return ConfigDifference.looksSensitive(path)
    }

    /// The commented default `config.toml` Vigie writes to a fresh folder, parsed (keys such as a module's
    /// `enabled` and `priority` have their default only there).
    nonisolated static let shippedDefaults: ConfigDocument =
        defaultConfigText.flatMap { try? ConfigDocument.parse($0) } ?? .empty

    /// The values that count as the default of a key: the setting's declared default, and the shipped default
    /// file's value (it may spell a duration differently, `24h` for `1d`). Empty when neither has one.
    public func defaultValues(for path: ConfigKeyPath) -> [ConfigValue] {
        var values: [ConfigValue] = []
        if let entry = schema.entries[path] {
            switch ConfigResolvedValue(defaultOf: entry.descriptor.kind) {
            case .bool(let value): values.append(.bool(value))
            case .int(let value): values.append(.int(value))
            case .double(let value): values.append(.double(value))
            case .string(let value): values.append(.string(value))
            case .duration(let value): values.append(.string(ConfigDuration.format(value)))
            case .strings(let value): values.append(.array(value.map(ConfigValue.string)))
            case .none: break
            }
        }
        if let shipped = Self.shippedDefaults.value(at: path) { values.append(shipped) }
        return values
    }

    /// The differences between this Mac's config and iCloud's that need a choice, or nil (Story 16.4).
    public func difference(
        thisMac: ConfigDocument, iCloud: ConfigDocument, adoptsWhenThisMacIsDefault: Bool = true
    ) -> ConfigDifference? {
        ConfigDifference.between(
            thisMac: thisMac, iCloud: iCloud, adoptsWhenThisMacIsDefault: adoptsWhenThisMacIsDefault,
            isMachineSpecific: { self.isMachineSpecific($0) },
            isSensitive: { self.isSensitive($0) }, defaultValues: { self.defaultValues(for: $0) })
    }

    /// Replaces the file at `url` with `data`, atomically (AD-8: only ConfigStore writes config files). Runs
    /// after every queued reload or write.
    public func replaceConfigFile(at url: URL, with data: Data) async throws(ConfigError) {
        let writer = writer
        let result: Result<Void, ConfigError> = await serialized {
            do throws(ConfigError) {
                try await writer.replace(contentsOf: data, at: url)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        if case .failure(let error) = result { throw error }
        logger.info("Replaced \(url.lastPathComponent, privacy: .public) for sync")
    }

    /// Writes the merge into the file at `url`, key by key through the TOML patcher: unaffected keys and comments
    /// stay byte-identical. All or nothing.
    public func applyConfigChanges(_ changes: [ConfigDifference.Change], to url: URL) async throws(ConfigError) {
        let writer = writer
        let writes = changes.map { (path: $0.path, value: $0.scalar) }
        let result: Result<Void, ConfigError> = await serialized {
            do throws(ConfigError) {
                try await writer.apply(writes, to: url)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        if case .failure(let error) = result { throw error }
        logger.info(
            "Merged \(changes.count, privacy: .public) setting(s) into \(url.lastPathComponent, privacy: .public)")
    }
}
