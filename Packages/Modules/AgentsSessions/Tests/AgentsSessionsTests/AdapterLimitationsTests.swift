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
}
