import AgentKit
import Foundation
import ModuleKit
import Testing
import os

@testable import AgentsSessions

private struct LimitedAdapter: AgentAdapter {
    var id: AgentID { "limited" }
    var name: LocalizedStringResource { "Limited Agent" }
    var capabilities: Set<AgentCapability> { [.hooks] }
    var limitations: [LocalizedStringResource] { ["Limited sessions can't show blocked"] }
    var integrationNotes: [LocalizedStringResource] { ["Review the new hooks first."] }
    func normalize(_ hook: HookPayload, sentAt: Date) -> [AgentEvent] { [] }
}

@MainActor @Suite struct AdapterLimitationsTests {
    private func model(_ adapters: [any AgentAdapter]) -> AgentIntegrationsModel {
        AgentIntegrationsModel(
            adapters: AgentAdapters(adapters), contexts: [:],
            installer: FakeInstaller(adapter: IntegrationFakeAdapter()),
            settings: FakeSettings(values: [:]), homeDirectory: URL(fileURLWithPath: "/Users/test"),
            log: Logger(subsystem: "test", category: "test"))
    }

    @Test func aRowCarriesTheAdaptersLimitations() {
        let rows = model([LimitedAdapter(), IntegrationFakeAdapter()]).rows
        #expect(rows[0].limitations == ["Limited sessions can't show blocked"])
        #expect(rows[1].limitations.isEmpty)
    }

    @Test func aRowCarriesTheAdaptersNotesAndTheInstallResultSaysThem() {
        let rows = model([LimitedAdapter(), IntegrationFakeAdapter()]).rows
        #expect(rows[0].notes == ["Review the new hooks first."])
        #expect(rows[1].notes.isEmpty)
        let result = IntegrationResult(appliedPaths: [], backupPaths: [])
        let text = IntegrationText.applied(.install, result, notes: rows[0].notes)
        #expect(text.contains("Review the new hooks first."))
        #expect(!IntegrationText.applied(.remove, result, notes: rows[0].notes).contains("Review"))
        #expect(!IntegrationText.applied(.install, result, kind: .statusLine, notes: rows[0].notes).contains("Review"))
    }
}
