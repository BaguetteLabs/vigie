import Foundation

/// The settings that differ between this Mac's `config.toml` and the one in iCloud, and the merge the user picks
/// from them (Story 16.4). Pure: no file access, no UI.
///
/// Documents are compared as parsed key/value maps, so comments, order and whitespace never count. A key counts
/// only when it is not machine-specific (`.local` settings never sync). A key that one side lacks equals the
/// other side's value when that value is the key's default. Values of secret or sensitive keys are never held:
/// the entry shows no text and cannot be chosen (the iCloud value stays).
public struct ConfigDifference: Sendable, Equatable {
    /// Which Mac's value a merged key takes.
    public enum Side: Sendable, Equatable {
        case thisMac
        case iCloud
    }

    /// One differing key.
    public struct Entry: Sendable, Equatable, Identifiable {
        public let path: ConfigKeyPath
        /// A short readable value; nil when this Mac has no value, or when the key is sensitive.
        public let thisMacText: String?
        /// A short readable value; nil when iCloud has no value, or when the key is sensitive.
        public let iCloudText: String?
        /// The key is a secret or looks sensitive: no value is shown or kept.
        public let isSensitive: Bool
        /// This Mac's value can be written to the iCloud file (not sensitive, and writable as a TOML scalar).
        public let canChoose: Bool
        let thisMacValue: ConfigValue?

        public var id: String { path.description }
    }

    /// A change to write to the iCloud `config.toml`: set `path` to `scalar`, or remove it when `scalar` is nil.
    public struct Change: Sendable, Equatable {
        public let path: ConfigKeyPath
        public let scalar: TOMLScalar?
    }

    /// The longest value text shown; longer values end with `…`.
    public static let maxValueLength = 60

    /// Differing keys, sorted by path.
    public let entries: [Entry]

    /// The iCloud config holds no customized setting while this Mac does (Story 16.4): uploading this Mac's
    /// settings is the default action, not adopting iCloud's.
    public let iCloudIsDefault: Bool

    init(entries: [Entry], iCloudIsDefault: Bool = false) {
        self.entries = entries
        self.iCloudIsDefault = iCloudIsDefault
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// The differences between the two documents, or nil when nothing needs a choice: the maps are equal, or this
    /// Mac has no setting beyond the defaults (nothing to lose by adopting iCloud's).
    ///
    /// - Parameters:
    ///   - adoptsWhenThisMacIsDefault: A `thisMac` document that holds only defaults needs no choice (turning
    ///     sync on adopts iCloud's). False when turning sync off, where adopting `thisMac` would drop the
    ///     settings the user sees now.
    ///   - isMachineSpecific: The key is a `.local` setting; it never counts.
    ///   - isSensitive: The key is a secret or looks sensitive; its values are never held.
    ///   - defaultValues: The values that count as the default of a key (the declared default and the shipped
    ///     file's, which may spell a duration differently); empty for a key without one.
    public static func between(
        thisMac: ConfigDocument, iCloud: ConfigDocument, adoptsWhenThisMacIsDefault: Bool = true,
        isMachineSpecific: (ConfigKeyPath) -> Bool,
        isSensitive: (ConfigKeyPath) -> Bool = looksSensitive,
        defaultValues: (ConfigKeyPath) -> [ConfigValue] = { _ in [] }
    ) -> ConfigDifference? {
        let mine = leaves(thisMac, isMachineSpecific)
        let theirs = leaves(iCloud, isMachineSpecific)
        func isDefault(_ path: ConfigKeyPath, _ value: ConfigValue?) -> Bool {
            guard let value else { return false }
            return defaultValues(path).contains { equivalent($0, value) }
        }
        if adoptsWhenThisMacIsDefault, mine.allSatisfy({ isDefault($0.key, $0.value) }) { return nil }
        let iCloudIsDefault = theirs.allSatisfy { isDefault($0.key, $0.value) }

        var entries: [Entry] = []
        for path in Set(mine.keys).union(theirs.keys).sorted() {
            let left = mine[path]
            let right = theirs[path]
            if equivalent(left, right) { continue }
            if left == nil, isDefault(path, right) { continue }
            if right == nil, isDefault(path, left) { continue }
            let sensitive = isSensitive(path)
            entries.append(
                Entry(
                    path: path, thisMacText: sensitive ? nil : left.map(describe),
                    iCloudText: sensitive ? nil : right.map(describe), isSensitive: sensitive,
                    canChoose: !sensitive && (left.map { scalar(for: $0) != nil } ?? true),
                    thisMacValue: sensitive ? nil : left))
        }
        return entries.isEmpty ? nil : ConfigDifference(entries: entries, iCloudIsDefault: iCloudIsDefault)
    }

    /// The writes that turn the iCloud file into the merge: one per entry the user set to "This Mac". Entries
    /// not in `selections` (or set to iCloud, or not choosable) change nothing, so the default is iCloud.
    public func changes(choosing selections: [ConfigKeyPath: Side]) -> [Change] {
        entries.compactMap { entry in
            guard selections[entry.path] == .thisMac, entry.canChoose else { return nil }
            return Change(path: entry.path, scalar: entry.thisMacValue.flatMap { Self.scalar(for: $0) })
        }
    }

    // MARK: - Pieces

    /// A key whose name says it holds a secret. Secrets live in the Keychain, so this is a second guard against
    /// showing one that was typed into a file by hand.
    public static func looksSensitive(_ path: ConfigKeyPath) -> Bool {
        let words = ["token", "secret", "password", "passphrase", "passcode", "credential", "api_key", "apikey"]
        return path.segments.contains { segment in
            let lowered = segment.lowercased()
            return words.contains { lowered.contains($0) }
        }
    }

    /// The value as a TOML scalar, or nil for dates, times and tables (never merged key by key).
    public static func scalar(for value: ConfigValue) -> TOMLScalar? {
        switch value {
        case .string(let string): return .string(string)
        case .int(let int): return .int(int)
        case .double(let double): return .double(double)
        case .bool(let bool): return .bool(bool)
        case .array(let items):
            var scalars: [TOMLScalar] = []
            for item in items {
                guard let scalar = scalar(for: item) else { return nil }
                scalars.append(scalar)
            }
            return .array(scalars)
        case .date, .localTime, .table: return nil
        }
    }

    /// A short readable form of a value, at most ``maxValueLength`` characters.
    public static func describe(_ value: ConfigValue) -> String {
        let text: String
        switch value {
        case .string(let string): text = "\"\(string)\""
        case .int(let int): text = String(int)
        case .double(let double): text = String(double)
        case .bool(let bool): text = bool ? "true" : "false"
        case .date(let date): text = date.formatted(.iso8601)
        case .localTime(let hour, let minute, let second):
            text = String(format: "%02d:%02d:%02d", hour, minute, second)
        case .array(let items): text = "[" + items.map(describe).joined(separator: ", ") + "]"
        case .table(let table): text = "{" + table.keys.sorted().joined(separator: ", ") + "}"
        }
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        guard singleLine.count > maxValueLength else { return singleLine }
        return String(singleLine.prefix(maxValueLength - 1)) + "…"
    }

    private static func leaves(_ document: ConfigDocument, _ isMachineSpecific: (ConfigKeyPath) -> Bool)
        -> [ConfigKeyPath: ConfigValue]
    {
        var out: [ConfigKeyPath: ConfigValue] = [:]
        for path in document.leafPaths(stoppingAt: isMachineSpecific) where !isMachineSpecific(path) {
            if let value = document.value(at: path) { out[path] = value }
        }
        return out
    }

    /// Equal values; an integer equals the same float.
    private static func equivalent(_ left: ConfigValue?, _ right: ConfigValue?) -> Bool {
        switch (left, right) {
        case (nil, nil): return true
        case (.int(let int)?, .double(let double)?), (.double(let double)?, .int(let int)?):
            return Double(int) == double
        case (.array(let a)?, .array(let b)?):
            return a.count == b.count && zip(a, b).allSatisfy { equivalent($0, $1) }
        case (let a?, let b?): return a == b
        default: return false
        }
    }
}
