import AgentKit
import Foundation

/// The `statusline` plan source (`plan_auth = statusline`, `docs/decisions/plan-usage-statusline.md`): plan windows
/// from the capture file `vigie statusline` writes each time Claude Code runs its status line command. No
/// credential, no network, no consent record.
///
/// The file is untrusted input: a missing, unreadable, malformed or foreign-version file is `noData`, never an
/// error alert. Percentages are Claude Code's `used_percentage` (0 to 100, the unit of the endpoint's
/// `utilization`) and reset times are Unix epoch seconds (the endpoint sends ISO-8601; the two parsers stay apart).
struct ClaudeStatusLineSource: Sendable {
    /// A capture older than this is returned stale (15 minutes): Claude Code runs the command on each assistant
    /// message, so a quiet session ages the value.
    static let staleAfter: TimeInterval = 900

    let directory: URL
    let reader: any ConfigFileReader

    /// The capture file of `account`, or nil for an id that is not a slug.
    func fileURL(for account: AgentAccount) -> URL? {
        AppEnvironment.statusLineFileURL(in: directory, account: account.id.rawValue)
    }

    func snapshot(account: AgentAccount, now: Date) throws(PlanUsageError) -> UsageSnapshot {
        guard let url = fileURL(for: account), let data = (try? reader.read(url)) ?? nil,
            let capture = try? JSONDecoder().decode(StatusLineCapture.self, from: data),
            capture.version == StatusLineCapture.currentVersion, capture.capturedAt.isFinite, capture.capturedAt > 0
        else { throw .noData }
        // A capture from the future (clock change) counts as taken now.
        let capturedAt = min(Date(timeIntervalSince1970: capture.capturedAt), now)
        var windows: [UsageWindow] = []
        for key in StatusLineCapture.windowKeys {
            guard let entry = capture.rateLimits[key], let used = Self.number(entry["used_percentage"]), used >= 0
            else { continue }
            var resetsAt: Date?
            if let seconds = Self.number(entry["resets_at"]) {
                let date = Date(timeIntervalSince1970: seconds)
                // The window rolled over since the capture: its percent no longer holds. Unknown, not the old value.
                guard date > now else { continue }
                resetsAt = date
            }
            windows.append(
                UsageWindow(
                    name: ClaudePlanUsageClient.windowNames[key] ?? key, used: used, limit: nil, resetsAt: resetsAt))
        }
        let aged = now.timeIntervalSince(capturedAt) > Self.staleAfter
        return UsageSnapshot(windows: windows, fetchedAt: capturedAt, isStale: aged || windows.isEmpty)
    }

    private static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite else { return nil }
        return number
    }
}
