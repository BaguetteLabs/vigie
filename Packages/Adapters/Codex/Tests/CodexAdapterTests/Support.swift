import AgentKit
import Foundation
import Testing
import os

@testable import CodexAdapter

struct StubResolver: ExecutableResolver {
    let paths: [String: URL]
    func resolve(_ name: String) async -> URL? { paths[name] }
}

final class RecordingRunner: ProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(URL, [String], Duration)] = []
    let result: Result<String, ProcessRunnerError>

    init(_ result: Result<String, ProcessRunnerError>) { self.result = result }

    var calls: [(URL, [String], Duration)] { lock.withLock { _calls } }

    func run(executableURL: URL, arguments: [String], timeout: Duration) async throws -> String {
        lock.withLock { _calls.append((executableURL, arguments, timeout)) }
        return try result.get()
    }
}

struct StaticSettings: ReadOnlySettings {
    let values: [String: any SettingValue]
    let defaults: DefaultsReadOnlySettings

    func value<T: SettingValue>(_ key: String, as type: T.Type) -> T? {
        (values[key] as? T) ?? defaults.value(key, as: type)
    }
}

struct NoSecrets: SecretStore {
    func read(_ key: String) async throws -> String? { nil }
    func write(_ value: String?, for key: String) async throws {}
}

struct NoHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

struct MemoryFiles: ConfigFileReader {
    let files: [String: String]
    func read(_ url: URL) throws -> Data? { files[url.path].map { Data($0.utf8) } }
}

func makeContext(settings: [String: any SettingValue] = [:], paths: [String: URL] = [:]) -> AdapterContextBox {
    AdapterContextBox(
        settings: StaticSettings(
            values: settings, defaults: DefaultsReadOnlySettings(descriptors: CodexAdapter().settings)),
        secrets: NoSecrets(), executables: StubResolver(paths: paths), http: NoHTTP(),
        log: Logger(subsystem: "fr.baguettelabs.vigie.tests", category: "codex"))
}

/// The recorded payloads in `Tests/Fixtures/<cli version>/<name>.json` (AD-23).
enum FixtureCatalog {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    static var versions: [String] {
        let items =
            (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent).filter { AgentVersion(raw: $0).semver != nil }.sorted()
    }

    static func names(version: String) -> [String] {
        let folder = root.appendingPathComponent(version, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    /// A synthetic, documented-not-live native hook payload (`Fixtures/hooks-documented/<name>.json`).
    static func hookRaw(_ name: String) throws -> JSONValue {
        let url = root.appendingPathComponent("hooks-documented/\(name).json")
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }

    static func raw(_ name: String, version: String = "0.167.0") throws -> JSONValue {
        let url = root.appendingPathComponent("\(version)/\(name).json")
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }
}
