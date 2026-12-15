import Foundation
import Testing

@testable import AgentKit

@Suite struct UsageSnapshotTests {
    @Test func staleDefaultsToFalseAndRoundTrips() throws {
        let window = UsageWindow(name: "5h", used: 3, limit: nil, resetsAt: nil)
        let fresh = UsageSnapshot(windows: [window], fetchedAt: Date(timeIntervalSince1970: 100))
        #expect(!fresh.isStale)
        let stale = UsageSnapshot(windows: [window], fetchedAt: Date(timeIntervalSince1970: 100), isStale: true)
        let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(stale))
        #expect(decoded == stale)
    }

    @Test func aSnapshotWrittenBeforeTheStaleFlagStillDecodes() throws {
        let json = #"{"windows":[],"fetchedAt":100}"#
        let snapshot = try JSONDecoder().decode(UsageSnapshot.self, from: Data(json.utf8))
        #expect(!snapshot.isStale)
    }

    @Test func noDataNeedsNoSignIn() {
        #expect(!PlanUsageError.noData.needsSignIn)
    }
}
