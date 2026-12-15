import Foundation
import Testing

@testable import VigieCore

/// A failed multi-key write puts the file back; if that fails too, the error says so.
@Suite struct ConfigWriterRollbackTests {
    @Test func aFailedRestoreIsReportedNotSwallowed() async throws {
        let fixture = ConfigFixture()
        try fixture.writeConfig("[closed]\nslots = 2\n")
        let writer = ConfigWriter()

        await #expect(
            throws: ConfigError.rollbackFailed(
                file: "config.toml", reason: "writeFailed(file: \"config.toml\", reason: \"no\")")
        ) {
            try await writer.apply(
                [("closed.slots", .int(4)), ("closed.slots.x", .int(1))], to: fixture.configURL,
                restore: { (_: Data, _: URL, name: String) throws(ConfigError) in
                    throw ConfigError.writeFailed(file: name, reason: "no")
                })
        }
    }

    @Test func aSuccessfulRestoreStillThrowsTheOriginalError() async throws {
        let fixture = ConfigFixture()
        try fixture.writeConfig("[closed]\nslots = 2\n")
        let writer = ConfigWriter()

        do {
            try await writer.apply([("closed.slots", .int(4)), ("closed.slots.x", .int(1))], to: fixture.configURL)
            Issue.record("expected a failure")
        } catch {
            if case .rollbackFailed = error { Issue.record("the restore worked") }
        }
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == "[closed]\nslots = 2\n")
    }
}
