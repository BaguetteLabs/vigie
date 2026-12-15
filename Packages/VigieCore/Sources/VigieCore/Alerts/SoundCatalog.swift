import Foundation

/// The built-in sounds and how a `[sounds]` value turns into a file (Stories 10.1, 10.2).
public struct SoundCatalog: Sendable {
    /// One bundled sound (`builtin:<name>`).
    public struct BuiltIn: Identifiable, Hashable, Sendable {
        /// The `<name>` of `builtin:<name>`.
        public let name: String
        public let label: LocalizedStringResource
        public var id: String { name }

        public init(name: String, label: LocalizedStringResource) {
            self.name = name
            self.label = label
        }

        public static func == (lhs: BuiltIn, rhs: BuiltIn) -> Bool { lhs.name == rhs.name }
        public func hash(into hasher: inout Hasher) { hasher.combine(name) }
    }

    public let builtIns: [BuiltIn]
    /// The macOS alert sounds (`system:<name>`), listed and located at runtime.
    public let systemSounds: SystemSoundLibrary
    private let locate: @Sendable (String) -> URL?

    /// - Parameters:
    ///   - locate: the file of a built-in name; nil when there is none.
    ///   - systemSounds: where the macOS sounds are; tests inject a temp folder.
    public init(
        builtIns: [BuiltIn], systemSounds: SystemSoundLibrary = .macOS,
        locate: @escaping @Sendable (String) -> URL?
    ) {
        self.builtIns = builtIns
        self.systemSounds = systemSounds
        self.locate = locate
    }

    /// File extension of the bundled sounds.
    public static let fileExtension = "wav"

    /// The four sounds shipped in VigieCore's resources (`Resources/Sounds/<name>.wav`).
    public static let bundled = SoundCatalog(
        builtIns: ["blocked", "failed", "done", "warn"].map {
            BuiltIn(name: $0, label: SettingsText.resource("sounds.builtin.\($0)"))
        },
        locate: { name in
            Bundle.module.url(forResource: name, withExtension: fileExtension, subdirectory: "Sounds")
                ?? Bundle.module.url(forResource: name, withExtension: fileExtension)
        })

    public func builtIn(named name: String) -> BuiltIn? { builtIns.first { $0.name == name } }

    /// What a value plays, or why it cannot.
    public enum Resolution: Equatable, Sendable {
        case silent
        case play(URL)
        case problem(SoundProblem.Reason)
        /// The value cannot play; the kind's default (or its bundled fallback) plays instead and the problem is
        /// still reported.
        case fallback(URL, SoundProblem.Reason)
    }

    /// Like ``resolve(_:fileManager:)`` for a sound key: a value that cannot play falls back to the key's default
    /// sound, then to its bundled sound, so an enabled kind always makes a sound. The reason is kept for the report.
    public func resolve(_ value: SoundValue, forKey key: String, fileManager: FileManager = .default) -> Resolution {
        let resolution = resolve(value, fileManager: fileManager)
        guard case .problem(let reason) = resolution, reason.fallsBack else { return resolution }
        for candidate in [SoundTable.defaultValue(for: key), .builtIn(SoundTable.naturalBuiltIn(for: key))] {
            if case .play(let url) = resolve(candidate, fileManager: fileManager) { return .fallback(url, reason) }
        }
        return resolution
    }

    /// True when `url` (symlinks followed) is a regular file. Reads the type only: the file is never opened.
    static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
        return values?.isRegularFile == true
    }

    /// Resolves `value` for `key`: built-ins through the catalog, custom files must exist and be readable.
    public func resolve(_ value: SoundValue, fileManager: FileManager = .default) -> Resolution {
        switch value {
        case .off:
            return .silent
        case .builtIn(let name):
            guard builtIn(named: name) != nil, let url = locate(name) else { return .problem(.unknownBuiltIn(name)) }
            return .play(url)
        case .system(let name):
            guard let url = systemSounds.url(for: name, fileManager: fileManager) else {
                return .problem(.systemSoundNotFound(name))
            }
            return .play(url)
        case .file(let url):
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                return .problem(.fileNotFound(url.path))
            }
            // A FIFO or device would block the player's actor when opened: only regular files play.
            guard Self.isRegularFile(url), fileManager.isReadableFile(atPath: url.path) else {
                return .problem(.unreadable(url.path))
            }
            return .play(url)
        case .invalid(let raw):
            return .problem(.invalidValue(raw))
        }
    }
}

/// A `[sounds]` value that cannot play, reported as a setup problem (Story 10.2).
public struct SoundProblem: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// The custom file is missing (path, `~` expanded).
        case fileNotFound(String)
        /// The custom file exists but cannot be read or decoded.
        case unreadable(String)
        /// `system:<name>` names no file in the macOS sounds folder on this Mac.
        case systemSoundNotFound(String)
        /// `builtin:<name>` names no bundled sound.
        case unknownBuiltIn(String)
        /// Neither `off`, `builtin:<name>` nor an absolute or `~` path.
        case invalidValue(String)
    }

    /// The `[sounds]` key, e.g. `blocked`.
    public let key: String
    public let reason: Reason

    public init(key: String, reason: Reason) {
        self.key = key
        self.reason = reason
    }
}

extension SoundProblem.Reason {
    /// A missing or unreadable file (chosen file or system sound) falls back to the kind's default sound; a wrong
    /// value or an unknown built-in is a setup mistake and stays silent until fixed.
    var fallsBack: Bool {
        switch self {
        case .fileNotFound, .unreadable, .systemSoundNotFound: true
        case .unknownBuiltIn, .invalidValue: false
        }
    }
}
