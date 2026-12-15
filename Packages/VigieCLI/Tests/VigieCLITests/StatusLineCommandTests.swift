import Darwin
import Foundation
import Testing
import Wire

@testable import VigieCLI

@Suite struct StatusLineCommandTests {
    static let full = """
        {"session_id":"abc","cwd":"/Users/someone/project","transcript_path":"/tmp/t.jsonl",
         "model":{"id":"claude-x","display_name":"X"},"workspace":{"current_dir":"/x"},
         "rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1765810000,"extra":"x"},
                        "seven_day":{"used_percentage":10,"resets_at":1766300000},
                        "spend_limit":{"used":1.5,"currency":"EUR","nested":{"a":1}},
                        "unknown":{"used_percentage":1}}}
        """

    struct Fixture {
        let root: URL
        let environment: AppEnvironment

        init() {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("vigie-sl-\(UUID().uuidString)")
            environment = AppEnvironment(flavor: .dev, applicationSupportURL: root, configFolderOverride: root)
        }

        func command(
            _ arguments: [String] = [], timeout: TimeInterval = StatusLineCommand.thenTimeout
        ) -> StatusLineCommand {
            StatusLineCommand(
                options: .parse(arguments), environment: environment,
                now: { Date(timeIntervalSince1970: 1_765_800_000) },
                thenTimeout: timeout)
        }

        func file(_ account: String = "default") -> URL { environment.statusLineFileURL(account: account)! }

        func capture(_ account: String = "default") throws -> StatusLineCapture? {
            guard let data = FileManager.default.contents(atPath: file(account).path) else { return nil }
            return try JSONDecoder().decode(StatusLineCapture.self, from: data)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func validJSONWritesOnlyRateLimits() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command().run(input: .init(data: Data(Self.full.utf8)))
        #expect(result == .init(status: 0, output: Data()))
        let text = try String(contentsOf: f.file(), encoding: .utf8)
        for secret in [
            "session_id", "cwd", "transcript", "model", "someone", "workspace", "unknown", "extra", "nested",
        ] {
            #expect(!text.contains(secret), "\(secret) leaked")
        }
        let capture = try #require(try f.capture())
        #expect(capture.version == 1)
        #expect(capture.account == "default")
        #expect(capture.capturedAt == 1_765_800_000)
        #expect(capture.rateLimits["five_hour"]?["used_percentage"] == .number(42.5))
        #expect(capture.rateLimits["five_hour"]?["resets_at"] == .number(1_765_810_000))
        #expect(capture.rateLimits["seven_day"]?["used_percentage"] == .number(10))
        #expect(capture.rateLimits["spend_limit"]?["currency"] == .string("EUR"))
    }

    @Test func missingRateLimitsWritesNothing() {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command().run(input: .init(data: Data(#"{"session_id":"abc","model":{"id":"x"}}"#.utf8)))
        #expect(result.status == 0)
        #expect(!FileManager.default.fileExists(atPath: f.file().path))
        #expect(!FileManager.default.fileExists(atPath: f.environment.statusLineDirectory.path))
    }

    @Test func malformedJSONExitsZeroAndWritesNothing() {
        let f = Fixture()
        defer { f.cleanup() }
        for text in ["", "not json", "{\"rate_limits\":", "[1,2]", "{\"rate_limits\":42}"] {
            let result = f.command().run(input: .init(data: Data(text.utf8)))
            #expect(result == .init(status: 0, output: Data()))
        }
        #expect(!FileManager.default.fileExists(atPath: f.file().path))
    }

    @Test func fileModeIs0600AndNoTempFileRemains() throws {
        let f = Fixture()
        defer { f.cleanup() }
        _ = f.command().run(input: .init(data: Data(Self.full.utf8)))
        let attributes = try FileManager.default.attributesOfItem(atPath: f.file().path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.environment.statusLineDirectory.path)
        #expect(names == ["default.json"])
    }

    @Test func rewriteReplacesTheFileAtomically() throws {
        let f = Fixture()
        defer { f.cleanup() }
        _ = f.command().run(input: .init(data: Data(Self.full.utf8)))
        let before = try #require(try? FileManager.default.attributesOfItem(atPath: f.file().path)[.systemFileNumber])
        let second = #"{"rate_limits":{"five_hour":{"used_percentage":7,"resets_at":1765811111}}}"#
        _ = f.command().run(input: .init(data: Data(second.utf8)))
        let after = try #require(try? FileManager.default.attributesOfItem(atPath: f.file().path)[.systemFileNumber])
        // A rename puts a new inode in place; a partial in-place write would keep the old one.
        #expect(before as? NSNumber != after as? NSNumber)
        let capture = try #require(try f.capture())
        #expect(capture.rateLimits["five_hour"]?["used_percentage"] == .number(7))
        #expect(capture.rateLimits["seven_day"] == nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.environment.statusLineDirectory.path)
        #expect(names == ["default.json"])
    }

    @Test func accountsHaveSeparateFiles() throws {
        let f = Fixture()
        defer { f.cleanup() }
        _ = f.command(["--account", "work"]).run(input: .init(data: Data(Self.full.utf8)))
        #expect(try f.capture("work")?.account == "work")
        #expect(try f.capture("default") == nil)
    }

    @Test func invalidAccountWritesNothing() throws {
        let f = Fixture()
        defer { f.cleanup() }
        for account in ["../evil", "A", "", "a/b", "9x"] {
            _ = f.command(["--account", account]).run(input: .init(data: Data(Self.full.utf8)))
        }
        #expect(!FileManager.default.fileExists(atPath: f.environment.statusLineDirectory.path))
    }

    @Test func thenRelaysStdoutAndGetsTheSameStdin() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command(["--then", "printf 'bar:'; cat"]).run(input: .init(data: Data(Self.full.utf8)))
        #expect(result.status == 0)
        #expect(result.output == Data("bar:".utf8) + Data(Self.full.utf8))
        #expect(try f.capture() != nil)
    }

    @Test func thenRelaysTheExitStatusUnchanged() {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command(["--then", "printf hi; exit 3"]).run(input: .init(data: Data("{}".utf8)))
        #expect(result == .init(status: 3, output: Data("hi".utf8)))
    }

    @Test func thenKeepsNoTrailingNewlineChange() {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command(["--then", "echo line"]).run(input: .init(data: Data("{}".utf8)))
        #expect(result.output == Data("line\n".utf8))
    }

    @Test func thenTimesOut() {
        let f = Fixture()
        defer { f.cleanup() }
        let started = ContinuousClock.now
        let result = f.command(["--then", "sleep 5; echo late"], timeout: 0.3).run(
            input: .init(data: Data(Self.full.utf8)))
        #expect(result == .init(status: 0, output: Data()))
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect((try? f.capture()) != nil)
    }

    @Test func thenThatDoesNotReadStdinDoesNotBreakTheCommand() {
        let f = Fixture()
        defer { f.cleanup() }
        let big = Data(repeating: 0x20, count: StatusLineCommand.maxStdinBytes)
        let result = f.command(["--then", "echo ok"]).run(input: .init(data: big))
        #expect(result == .init(status: 0, output: Data("ok\n".utf8)))
    }

    @Test func missingThenCommandPrintsNothing() {
        let f = Fixture()
        defer { f.cleanup() }
        let result = f.command().run(input: .init(data: Data(Self.full.utf8)))
        #expect(result.output.isEmpty)
    }

    @Test func hugeStdinIsNotCapturedButStillReachesThen() {
        let f = Fixture()
        defer { f.cleanup() }
        var data = Data(Self.full.utf8)
        data.append(Data(repeating: 0x20, count: StatusLineCommand.maxStdinBytes))
        let bounded = Data(data.prefix(StatusLineCommand.maxStdinBytes))
        let result = f.command(["--then", "wc -c"]).run(input: .init(data: bounded, truncated: true))
        #expect(!FileManager.default.fileExists(atPath: f.file().path))
        #expect(
            String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == "\(StatusLineCommand.maxStdinBytes)")
    }

    @Test func liveInputIsBoundedByTheLimit() throws {
        let pipe = Pipe()
        let payload = Data(repeating: 0x41, count: StatusLineCommand.maxStdinBytes + 1000)
        let writing = pipe.fileHandleForWriting
        Thread.detachNewThread {
            try? writing.write(contentsOf: payload)
            try? writing.close()
        }
        let input = StatusLineCommand.read(from: pipe.fileHandleForReading)
        #expect(input.truncated)
        #expect(input.data.count == StatusLineCommand.maxStdinBytes)
    }

    @Test func cliRoutesStatusLineAndNeverFails() {
        let f = Fixture()
        defer { f.cleanup() }
        var relayed = Data()
        var lines: [String] = []
        let status = CLI.run(
            arguments: ["statusline", "--account", "work", "--then", "printf x", "--unknown"],
            statusLineInput: { .init(data: Data(Self.full.utf8)) }, statusLineEnvironment: f.environment,
            rawOutput: { relayed.append($0) }, output: { lines.append($0) })
        #expect(status == 0)
        #expect(relayed == Data("x".utf8))
        #expect(lines.isEmpty)
        #expect((try? f.capture("work")) != nil)
    }
}
