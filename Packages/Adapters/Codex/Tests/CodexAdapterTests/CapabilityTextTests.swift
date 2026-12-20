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

    @Test func withHooksInstalledBlockedIsShownForApprovalsOnly() {
        let files = [
            "/Users/romain/.codex/hooks.json":
                #"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/Users/romain/.local/bin/vigie hook codex"}]}]}}"#
        ]
        let adapter = CodexAdapter(
            fileReader: MemoryFiles(files: files), homeDirectory: URL(fileURLWithPath: "/Users/romain"))
        let lines = adapter.limitations.map { String(localizedEnglish: $0) }
        #expect(!lines.contains("Codex sessions can't show blocked"))
        #expect(lines.contains("Codex sessions show blocked for approval prompts only"))
        #expect(lines.contains("Codex sessions can't show failed"))
    }

    @Test func theTrustNoteIsAlwaysThere() {
        let notes = CodexAdapter().integrationNotes.map { String(localizedEnglish: $0) }
        #expect(notes == ["Codex asks you to review new hooks with /hooks before they run."])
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
