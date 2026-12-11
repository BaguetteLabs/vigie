import AgentKit
import ModuleKit
import Observation
import SwiftUI

/// What the Ask AI terminal block shows and writes (`terminal`, `ask_open_in`), through the module's settings.
@MainActor @Observable
final class AskTerminalSettingsModel {
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
    }

    private(set) var terminal = AgentsSessionsModule.autoTerminal
    private(set) var openIn = AgentsSessionsModule.defaultAskOpenIn
    private(set) var choices: [Choice] = []
    /// The terminal Ask AI would use now supports tabs: only then does "Open in" show.
    private(set) var showsOpenIn = false

    private let module: AgentsSessionsModule

    init(module: AgentsSessionsModule) {
        self.module = module
        refresh()
    }

    func refresh() {
        terminal = module.terminalSetting
        openIn = module.askOpenIn
        var list = [
            Choice(
                id: AgentsSessionsModule.autoTerminal, name: IntegrationText.string("agentsSessions.askTerminal.auto"))
        ]
        list += module.installedTerminals.map { Choice(id: $0.id.rawValue, name: String(localized: $0.name)) }
        if !list.contains(where: { $0.id == terminal }) {
            let name =
                TerminalID(terminal).flatMap { module.terminals.anyAdapter(for: $0) }.map { String(localized: $0.name) }
                ?? terminal
            list.append(
                Choice(id: terminal, name: IntegrationText.format("agentsSessions.askTerminal.notInstalled", name)))
        }
        choices = list
        showsOpenIn = module.resolveAskTerminal().adapter?.supportsNewTab ?? false
    }

    func select(terminal value: String) {
        guard value != terminal, let settings = module.settings else { return }
        terminal = value
        Task {
            try? await settings.set(value, for: "terminal")
            refresh()
        }
    }

    func select(openIn value: TerminalOpenMode) {
        guard value != openIn, let settings = module.settings else { return }
        openIn = value
        Task { try? await settings.set(value.rawValue, for: "ask_open_in") }
    }
}

/// The Ask AI terminal block of Settings › Agents: a regular macOS window, native controls (like the
/// integration block below it).
struct AskTerminalSettingsView: View {
    @State private var model: AskTerminalSettingsModel

    init(module: AgentsSessionsModule) {
        _model = State(initialValue: AskTerminalSettingsModel(module: module))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: IntegrationMetrics.lineSpacing) {
            Picker(
                selection: Binding(get: { model.terminal }, set: { model.select(terminal: $0) })
            ) {
                ForEach(model.choices) { choice in
                    Text(verbatim: choice.name).tag(choice.id)
                }
            } label: {
                Text(verbatim: IntegrationText.string("agentsSessions.askTerminal.label"))
            }
            if model.showsOpenIn {
                Picker(
                    selection: Binding(get: { model.openIn }, set: { model.select(openIn: $0) })
                ) {
                    Text(verbatim: IntegrationText.string("agentsSessions.askTerminal.window")).tag(
                        TerminalOpenMode.window)
                    Text(verbatim: IntegrationText.string("agentsSessions.askTerminal.tab")).tag(TerminalOpenMode.tab)
                } label: {
                    Text(verbatim: IntegrationText.string("agentsSessions.askTerminal.openIn"))
                }
            }
            Text(verbatim: IntegrationText.string("agentsSessions.askTerminal.help"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.refresh() }
    }
}
