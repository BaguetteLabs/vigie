import Foundation
import ModuleKit

/// One `[sounds]` value (SPEC §11): `"off"`, `"builtin:<name>"` (a sound shipped with Vigie), `"system:<name>"` (a
/// file of the macOS alert sounds folder, read at runtime), `"file:<path>"` (a file the user chose), or a bare path
/// to a custom file (the form written before the picker had groups; still read, never rewritten on its own).
/// `bundled:<name>` is read as `builtin:<name>`.
public enum SoundValue: Hashable, Sendable {
    case off
    case builtIn(String)
    /// A macOS system sound by file name without extension (`Glass`).
    case system(String)
    /// A custom file, `~` expanded.
    case file(URL)
    /// Anything else (a relative path, an empty `builtin:`): a setup problem, never a sound.
    case invalid(String)

    public static let builtInPrefix = "builtin:"
    public static let bundledAlias = "bundled:"
    public static let systemPrefix = "system:"
    public static let filePrefix = "file:"

    public init(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed == "off" {
            self = .off
        } else if let name = Self.rest(of: trimmed, after: Self.builtInPrefix)
            ?? Self.rest(of: trimmed, after: Self.bundledAlias)
        {
            self = name.isEmpty ? .invalid(raw) : .builtIn(name)
        } else if let name = Self.rest(of: trimmed, after: Self.systemPrefix) {
            self = name.isEmpty || name.contains("/") ? .invalid(raw) : .system(name)
        } else if let path = Self.rest(of: trimmed, after: Self.filePrefix) {
            self = Self.isPath(path) ? .file(Self.url(path)) : .invalid(raw)
        } else if Self.isPath(trimmed) {
            self = .file(Self.url(trimmed))
        } else {
            self = .invalid(raw)
        }
    }

    /// The config text for this value (custom files are written with the home folder abbreviated to `~`).
    public var raw: String {
        switch self {
        case .off: "off"
        case .builtIn(let name): Self.builtInPrefix + name
        case .system(let name): Self.systemPrefix + name
        case .file(let url): Self.filePrefix + (url.path as NSString).abbreviatingWithTildeInPath
        case .invalid(let raw): raw
        }
    }

    public var isOff: Bool { self == .off }

    private static func rest(of text: String, after prefix: String) -> String? {
        text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : nil
    }

    private static func isPath(_ text: String) -> Bool { text.hasPrefix("/") || text == "~" || text.hasPrefix("~/") }

    private static func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
}

/// The `[sounds]` table as Notifier reads it.
public struct SoundSettings: Equatable, Sendable {
    public var enabled: Bool
    /// `[sounds]` key → raw value.
    public var values: [String: String]

    public init(enabled: Bool, values: [String: String]) {
        self.enabled = enabled
        self.values = values
    }

    /// No sound at all (used before the config loads).
    public static let silent = SoundSettings(enabled: false, values: [:])

    /// The value of `key`; nil when the table has no such key.
    public func value(for key: String) -> SoundValue? { values[key].map(SoundValue.init) }

    /// Reads `[sounds]` from `store` (resolved: file value or schema default). The App builds the
    /// ``NotifierSoundSink`` config closure from this; nothing else reads `[sounds]` for playback (AD-13).
    @MainActor public static func read(from store: ConfigStore) -> SoundSettings {
        var values: [String: String] = [:]
        for key in SoundTable.allSoundKeys {
            if let value = store.value(path(key), as: String.self) { values[key] = value }
        }
        return SoundSettings(enabled: store.value(path("enabled"), as: Bool.self) ?? false, values: values)
    }

    public static func path(_ key: String) -> ConfigKeyPath { CoreSettings.path("sounds", key) }
}
