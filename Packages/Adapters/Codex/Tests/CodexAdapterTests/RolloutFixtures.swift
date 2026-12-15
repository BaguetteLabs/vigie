import AgentKit
import Foundation

@testable import CodexAdapter

/// The synthetic rollout samples in `Tests/Fixtures/rollout-sample/` (`0.173.0-alpha.4.1`, schema sample).
enum RolloutFixture {
    static let folder = FixtureCatalog.root.appendingPathComponent("rollout-sample", isDirectory: true)
    static let names = [
        "normal-turn", "two-turns", "resumed", "unknown-types", "truncated-last-line", "malformed-line", "empty",
    ]

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent("\(name).jsonl"))
    }

    /// The complete lines of the file (a last line without a newline is not complete).
    static func completeLines(_ data: Data) -> [Data] {
        var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Data($0) }
        _ = lines.popLast()
        return lines
    }

    static let fallback = Date(timeIntervalSince1970: 1_000)

    /// Replays the complete lines of a fixture through a fresh decoder.
    static func replay(_ name: String) throws -> (events: [AgentEvent], decoder: CodexRolloutDecoder) {
        var decoder = CodexRolloutDecoder()
        var events: [AgentEvent] = []
        for line in completeLines(try data(name)) { events += decoder.decode(line: line, fallback: fallback) }
        return (events, decoder)
    }
}
