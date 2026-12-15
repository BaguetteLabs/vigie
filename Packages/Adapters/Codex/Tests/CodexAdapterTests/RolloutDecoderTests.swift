import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

@Suite struct RolloutDecoderTests {
    private let session = "00000000-0000-4000-8000-00000000a001"

    @Test func normalTurnMapsToStartPromptAndEnd() throws {
        let (events, decoder) = try RolloutFixture.replay("normal-turn")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd])
        for event in events {
            #expect(event.context.sessionKey == SessionKey(agentID: "codex", sessionID: session))
            #expect(event.context.cwd?.path == "/work/sample-project")
        }
        #expect(decoder.model == "sample-model")
        #expect(!decoder.turnOpen)
        #expect(decoder.counts.malformed == 0)
        #expect(events[1].context.at == WireDate.date(from: "2026-12-01T10:00:01.000Z"))
    }

    @Test func twoTurnsGiveTwoPromptsAndTwoEnds() throws {
        let (events, _) = try RolloutFixture.replay("two-turns")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd, .promptSubmit, .turnEnd])
    }

    @Test func aResumedSessionDoesNotStartTwice() throws {
        let (events, _) = try RolloutFixture.replay("resumed")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd, .promptSubmit, .turnEnd])
    }

    @Test func unknownRecordsAreIgnoredAndCounted() throws {
        let (events, decoder) = try RolloutFixture.replay("unknown-types")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd])
        #expect(decoder.counts.ignored >= 4)
        #expect(decoder.counts.malformed == 2)  // `[1,2,3]` and `"text"` are not objects
    }

    @Test func malformedLinesAreSkippedAndCounted() throws {
        let (events, decoder) = try RolloutFixture.replay("malformed-line")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd])
        #expect(decoder.counts.malformed == 2)
    }

    @Test func aTruncatedLastLineIsNotComplete() throws {
        let data = try RolloutFixture.data("truncated-last-line")
        #expect(data.last != UInt8(ascii: "\n"))
        let (events, decoder) = try RolloutFixture.replay("truncated-last-line")
        #expect(events.map(\.name) == [.sessionStart, .promptSubmit, .turnEnd])
        #expect(decoder.counts.malformed == 0)
        // Fed to the decoder anyway, the cut line is only malformed: it never throws.
        var copy = decoder
        let cut = Data(data.split(separator: UInt8(ascii: "\n")).last!)
        #expect(copy.decode(line: cut, fallback: RolloutFixture.fallback).isEmpty)
        #expect(copy.counts.malformed == 1)
    }

    @Test func anEmptyFileGivesNothing() throws {
        let (events, decoder) = try RolloutFixture.replay("empty")
        #expect(events.isEmpty)
        #expect(decoder.counts.lines == 0)
    }

    @Test func aLineOverTheBoundIsDroppedAndCounted() {
        var decoder = CodexRolloutDecoder()
        let filler = String(repeating: "a", count: CodexRolloutDecoder.maxLineBytes)
        let long = Data(#"{"type":"session_meta","payload":{"session_id":"s","pad":"\#(filler)"}}"#.utf8)
        #expect(long.count > CodexRolloutDecoder.maxLineBytes)
        #expect(decoder.decode(line: long, fallback: RolloutFixture.fallback).isEmpty)
        #expect(decoder.counts.oversize == 1)
        #expect(decoder.sessionID == nil)
    }

    @Test func recordsBeforeSessionMetaAreOrphans() {
        var decoder = CodexRolloutDecoder()
        let line = Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8)
        #expect(decoder.decode(line: line, fallback: RolloutFixture.fallback).isEmpty)
        #expect(decoder.counts.orphans == 1)
    }

    @Test func aMissingTimestampUsesTheFallback() {
        var decoder = CodexRolloutDecoder()
        let line = Data(#"{"type":"session_meta","payload":{"session_id":"s","cwd":"/work/x"}}"#.utf8)
        let events = decoder.decode(line: line, fallback: RolloutFixture.fallback)
        #expect(events.first?.context.at == RolloutFixture.fallback)
    }

    @Test func aTurnContextUpdatesFolderAndModelForLaterEvents() {
        var decoder = CodexRolloutDecoder()
        _ = decoder.decode(
            line: Data(#"{"type":"session_meta","payload":{"session_id":"s","cwd":"/work/a"}}"#.utf8),
            fallback: RolloutFixture.fallback)
        let context = Data(#"{"type":"turn_context","payload":{"cwd":"/work/b","model":"m2"}}"#.utf8)
        #expect(decoder.decode(line: context, fallback: RolloutFixture.fallback).isEmpty)
        let start = Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8)
        let events = decoder.decode(line: start, fallback: RolloutFixture.fallback)
        #expect(events.first?.context.cwd?.path == "/work/b")
        #expect(decoder.model == "m2")
    }

    @Test func noFixtureEverProducesBlockedOrFailed() throws {
        for name in RolloutFixture.names {
            let (events, _) = try RolloutFixture.replay(name)
            for event in events {
                #expect(event.name != .needsInput, "\(name)")
                #expect(event.name != .sessionError, "\(name)")
            }
        }
    }
}
