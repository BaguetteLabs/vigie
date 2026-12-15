import AgentKit
import Foundation
import Testing

@testable import CodexAdapter

@Suite struct CapabilityTextTests {
    @Test func settingsStateWhatCodexCannotShow() {
        let lines = CodexAdapter().limitations.map { String(localizedEnglish: $0) }
        #expect(lines.contains("Codex sessions can't show blocked"))
        #expect(lines.contains("Codex sessions can't show failed"))
        #expect(lines.count == 3)
    }

    @Test func frenchTextExistsForEveryLimit() {
        for limit in CodexAdapter().limitations {
            var french = limit
            french.locale = Locale(identifier: "fr")
            #expect(String(localized: french) != String(localizedEnglish: limit))
        }
    }

    @Test func noCapabilityPromisesBlockedOrFailedFromTranscripts() {
        // `notify` and the rollout files carry no approval request and no error: the adapter emits neither event.
        for name in RolloutFixture.names {
            let events = (try? RolloutFixture.replay(name).events) ?? []
            #expect(!events.contains { [.needsInput, .sessionError].contains($0.name) })
        }
    }
}
