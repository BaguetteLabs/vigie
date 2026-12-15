import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

/// Story 8.3 with synthetic rollout fixtures (`Tests/Fixtures/rollout-sample/usage-*.jsonl`), a fake file system
/// and an injected clock. The `0.167.0` rollout shape and real `rate_limits` are unverified.
enum UsageFixture {
    /// 2026-12-01T10:30:00Z: the fixtures' reset times are set against it.
    static let now = Date(timeIntervalSince1970: 1_796_121_000)

    static func text(_ name: String) throws -> String {
        String(decoding: try RolloutFixture.data(name), as: UTF8.self)
    }

    static func latest(_ name: String, now: Date = now) throws -> CodexRateLimitSnapshot? {
        CodexRateLimitDecoder.latest(
            in: try RolloutFixture.data(name), startsMidLine: false, fallback: .distantPast, now: now)
    }
}

@Suite struct RateLimitDecoderTests {
    @Test func fiveHourAndWeeklyKeepTheNewestRecord() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-5h-weekly"))
        #expect(snapshot.windows.map(\.minutes) == [300, 10_080])
        #expect(snapshot.windows.map(\.usedPercent) == [42.5, 21])
        #expect(snapshot.windows.map(\.usageName) == ["5h", "weekly"])
        #expect(snapshot.windows.first?.resetsAt == UsageFixture.now.addingTimeInterval(3000))
        #expect(snapshot.planType == "sample-plan")
        #expect(snapshot.hasLimits)
        #expect(snapshot.tokens?.total == 410)
        #expect(snapshot.tokens?.input == 400 && snapshot.tokens?.cachedInput == 140)
        #expect(snapshot.tokens?.output == 70 && snapshot.tokens?.reasoningOutput == 10)
        #expect(snapshot.tokens?.cacheWriteInput == 0)
        #expect(snapshot.at == WireDate.date(from: "2026-12-01T10:20:00.000Z"))
    }

    @Test func weeklyOnlyHasOneWindowWhateverItsKey() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-weekly-only"))
        #expect(snapshot.windows.map(\.minutes) == [10_080])
        #expect(snapshot.windows.first?.usedPercent == 33)
    }

    @Test func aMonthlyWindowIsKeptAndLabeledByLength() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-monthly"))
        #expect(snapshot.windows.map(\.minutes) == [43_200])
        #expect(snapshot.windows.first?.usageName == "720 h")
    }

    @Test func labelsFollowTheLength() {
        #expect(CodexRateWindow.label(minutes: 300) == "5 h")
        #expect(CodexRateWindow.label(minutes: 10_080) == "7 d")
        #expect(CodexRateWindow.label(minutes: 90) == "90 min")
        #expect(CodexRateWindow.label(minutes: 120) == "2 h")
        #expect(CodexRateWindow(minutes: 1_440, usedPercent: 1, resetsAt: nil).usageName == "daily")
    }

    @Test func aRecordWithoutRateLimitsGivesTokensAndNoWindow() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-no-rate-limits"))
        #expect(snapshot.windows.isEmpty)
        #expect(!snapshot.hasLimits)
        #expect(snapshot.tokens?.total == 60)
    }

    @Test func aWindowThatAlreadyResetIsDroppedNotShownWithItsOldPercent() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-rolled-over"))
        #expect(snapshot.windows.map(\.minutes) == [10_080])
        let later = try #require(
            try UsageFixture.latest("usage-rolled-over", now: UsageFixture.now.addingTimeInterval(90_000)))
        #expect(later.windows.isEmpty)
        #expect(later.hasLimits)
    }

    @Test func malformedLinesAndWindowsAreSkipped() throws {
        let snapshot = try #require(try UsageFixture.latest("usage-malformed"))
        #expect(snapshot.windows.map(\.minutes) == [10_080])
        let line = Data(
            #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":"high","window_minutes":300,"resets_at":1},"secondary":7}}}"#
                .utf8)
        let bad = CodexRateLimitDecoder.snapshot(line: line, fallback: UsageFixture.now, now: UsageFixture.now)
        #expect(bad?.windows.isEmpty == true)
        #expect(
            CodexRateLimitDecoder.latest(
                in: Data("garbage\n{}\n[1]\n".utf8), startsMidLine: false, fallback: .now, now: .now) == nil)
        #expect(CodexRateLimitDecoder.latest(in: Data(), startsMidLine: false, fallback: .now, now: .now) == nil)
    }

    @Test func percentIsClampedAndNullOrLengthlessWindowsAreSkipped() {
        let reset = Int(UsageFixture.now.timeIntervalSince1970) + 100
        func line(_ primary: String, _ secondary: String) -> Data {
            Data(
                #"{"type":"event_msg","timestamp":"2026-12-01T10:20:00.000Z","payload":{"type":"token_count","rate_limits":{"plan_type":"p","primary":\#(primary),"secondary":\#(secondary)}}}"#
                    .utf8)
        }
        let clamped = CodexRateLimitDecoder.snapshot(
            line: line(
                #"{"used_percent":140,"window_minutes":300,"resets_at":\#(reset)}"#,
                #"{"used_percent":-5,"window_minutes":10080,"resets_at":null}"#),
            fallback: .distantPast, now: UsageFixture.now)
        #expect(clamped?.windows.map(\.usedPercent) == [100, 0])
        #expect(clamped?.windows.last?.resetsAt == nil)
        let skipped = CodexRateLimitDecoder.snapshot(
            line: line(#"{"used_percent":5,"window_minutes":null,"resets_at":\#(reset)}"#, "null"),
            fallback: .distantPast, now: UsageFixture.now)
        #expect(skipped?.windows.isEmpty == true)
    }

    @Test func aTailReadDropsItsFirstPartialLineAndAnUnfinishedLastLine() throws {
        let full = try UsageFixture.text("usage-5h-weekly")
        let lines = full.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let last = try #require(lines.last)
        let tail = Data((String(last.suffix(200)) + "\n" + last + "\n" + String(last.prefix(50))).utf8)
        let snapshot = CodexRateLimitDecoder.latest(
            in: tail, startsMidLine: true, fallback: .distantPast, now: UsageFixture.now)
        #expect(snapshot?.windows.map(\.minutes) == [300, 10_080])
    }
}
