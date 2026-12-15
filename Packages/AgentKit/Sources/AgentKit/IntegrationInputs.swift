import Foundation

/// What App assembly knows and an adapter needs to plan its integration edits (AD-22): the CLI link path and the
/// folders the agent's config lives under.
public struct IntegrationInputs: Hashable, Sendable {
    /// Absolute path of `~/.local/bin/<AppEnvironment.cliName>` (`CLIInstaller.linkURL.path`). Hooks always call
    /// this path, never a bare name.
    public let cliPath: String
    /// The user's home folder (user-scope agent config, e.g. `~/.claude/settings.json`).
    public let homeDirectory: URL
    /// The project folder for project-scope agent config; nil when none was chosen.
    public let projectDirectory: URL?

    public init(cliPath: String, homeDirectory: URL, projectDirectory: URL? = nil) {
        self.cliPath = cliPath
        self.homeDirectory = homeDirectory
        self.projectDirectory = projectDirectory
    }

    /// The exact managed hook command for `agent` (AD-22): `<cli path> hook <adapter id>`. A path with characters
    /// a shell would split or expand is single-quoted. Plans add or remove only entries with this exact command.
    public func hookCommand(for agent: AgentID) -> String {
        "\(Self.shellQuoted(cliPath)) hook \(agent.rawValue)"
    }

    // MARK: Status line bridge

    /// The command the status line bridge installs for one Account: `<cli path> statusline --account <id>`, or,
    /// wrapping the user's own command, `… --then '<original>'` (single-quoted, a quote written `'\''`).
    public func statusLineCommand(account: AccountID, wrapping original: String? = nil) -> String {
        let base = "\(Self.shellQuoted(cliPath)) statusline --account \(account.rawValue)"
        guard let original else { return base }
        return base + " --then " + Self.singleQuoted(original)
    }

    /// What ``statusLineCommand(account:wrapping:)`` made of `command` for this build's CLI and `account`.
    public enum StatusLineBridge: Equatable, Sendable {
        /// Not a Vigie bridge command: the user's own (or none).
        case notManaged
        /// This build's bridge for the Account; `original` is the wrapped command (nil: no command was wrapped).
        case managed(original: String?)
        /// Another Vigie build's bridge, or another Account's: left alone.
        case other
    }

    /// Classifies `command`. Exact on this build's prefix; a command that has the shape of a Vigie bridge
    /// (`<…/vigie or …/vigie-dev> statusline --account <id>…`) but another path or Account is `other`.
    public func statusLineBridge(of command: String, account: AccountID) -> StatusLineBridge {
        let base = statusLineCommand(account: account)
        if command == base { return .managed(original: nil) }
        if command.hasPrefix(base + " --then "),
            let original = Self.unquoted(String(command.dropFirst(base.count + " --then ".count)))
        {
            return .managed(original: original)
        }
        return Self.looksLikeBridge(command) ? .other : .notManaged
    }

    static func looksLikeBridge(_ command: String) -> Bool {
        guard let range = command.range(of: " statusline --account ") else { return false }
        var program = String(command[..<range.lowerBound])
        if program.hasPrefix("'"), program.hasSuffix("'"), program.count >= 2 {
            program = String(program.dropFirst().dropLast())
        }
        let name = program.split(separator: "/").last.map(String.init) ?? program
        return name == "vigie" || name == "vigie-dev"
    }

    static func singleQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The text a ``singleQuoted(_:)`` produced, or nil when `quoted` is anything else.
    static func unquoted(_ quoted: String) -> String? {
        var result = ""
        var rest = Substring(quoted)
        guard rest.first == "'" else { return nil }
        rest = rest.dropFirst()
        while let quote = rest.firstIndex(of: "'") {
            result += rest[..<quote]
            rest = rest[rest.index(after: quote)...]
            if rest.isEmpty { return result }
            guard rest.hasPrefix("\\''") else { return nil }
            result += "'"
            rest = rest.dropFirst(3)
        }
        return nil
    }

    static func shellQuoted(_ path: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+@:,")
        guard !path.isEmpty, path.unicodeScalars.allSatisfy(safe.contains) else {
            return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return path
    }
}

/// Reads an agent config file for an integration plan. Injected so plans are testable without touching `~`.
public protocol ConfigFileReader: Sendable {
    /// The file's bytes, or nil when it does not exist. Throws on any other read error.
    func read(_ url: URL) throws -> Data?
    /// True when `url` is an existing folder (an Account's config location, Story 7.11). Default: the file
    /// system.
    func directoryExists(_ url: URL) -> Bool
}

extension ConfigFileReader {
    public func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

/// An Account's config location (Story 7.11) that does not exist: the integration cannot be installed there
/// until the agent has created it (or the user fixes the path). `path` is the location as the user wrote it;
/// it is user text, shown only in sensitive fields (Privacy mode, AD-24).
public struct MissingAccountLocation: Error, Hashable, Sendable {
    public let account: AccountID
    public let path: String

    public init(account: AccountID, path: String) {
        self.account = account
        self.path = path
    }
}

/// `ConfigFileReader` over the file system.
public struct FileSystemConfigFileReader: ConfigFileReader {
    public init() {}

    public func read(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
}
