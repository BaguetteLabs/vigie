import AgentKit
import AppKit
import ModuleKit
import SwiftUI

/// The `agents.sessions` block of Settings › Agents (Story 4.7), below the generated rows. The Settings window
/// is a regular macOS window: native controls, no island theme tokens (like the generated settings controls).
/// Per adapter: name, detected version and support, connection status, Connect (Install when some Account
/// location lacks hooks) / Disconnect, each Account location's state when there are several, and the pending
/// diff with Apply / Cancel.
struct AgentIntegrationsView: View {
    let model: AgentIntegrationsModel

    var body: some View {
        VStack(alignment: .leading, spacing: IntegrationMetrics.rowSpacing) {
            Text(verbatim: IntegrationText.string("agentsSessions.integration.title"))
                .font(.headline)
            ForEach(model.rows) { row in
                AgentIntegrationRow(row: row, model: model)
            }
            // Keep-awake is the core `[general] prevent_idle_sleep` key (Story 4.12): modules cannot write core
            // settings, so the toggle stays in General and this note points to it.
            Text(verbatim: IntegrationText.string("agentsSessions.settings.keepAwake"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.refresh() }
    }
}

enum IntegrationMetrics {
    static let rowSpacing: CGFloat = 12
    static let lineSpacing: CGFloat = 4
    static let diffMaxHeight: CGFloat = 240
    static let diffPadding: CGFloat = 8
    static let diffCornerRadius: CGFloat = 6
    static let diffWindowSize = NSSize(width: 760, height: 560)
    static let diffWindowMinSize = NSSize(width: 360, height: 240)
    static let diffWindowPadding: CGFloat = 12
}

struct AgentIntegrationRow: View {
    let row: AgentIntegrationsModel.Row
    let model: AgentIntegrationsModel

    var body: some View {
        VStack(alignment: .leading, spacing: IntegrationMetrics.lineSpacing) {
            LabeledContent {
                HStack {
                    if row.phase == .working {
                        ProgressView().controlSize(.small)
                    }
                    if row.canDisconnect {
                        Button {
                            Task { await model.disconnect(row.id) }
                        } label: {
                            Text(verbatim: IntegrationText.string("agentsSessions.integration.disconnect"))
                        }
                        .disabled(isBusy)
                    }
                    if row.canConnect {
                        Button {
                            Task { await model.connect(row.id) }
                        } label: {
                            Text(
                                verbatim: IntegrationText.string(
                                    row.isRepair
                                        ? "agentsSessions.integration.install" : "agentsSessions.integration.connect"))
                        }
                        .disabled(isBusy)
                    }
                }
            } label: {
                Text(verbatim: row.name)
                Text(verbatim: IntegrationText.status(row.status))
            }
            Text(verbatim: IntegrationText.support(row.support))
                .font(.caption)
                .foregroundStyle(isWarning ? .primary : .secondary)
            // Story 7.11: with several Accounts, one line per Account's config location.
            if row.locations.count > 1 {
                ForEach(row.locations) { location in
                    Text(verbatim: IntegrationText.location(location, home: model.homeDirectory))
                        .font(.caption)
                        .foregroundStyle(location.state == .installed ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            phaseView
        }
        .accessibilityElement(children: .contain)
    }

    private var isBusy: Bool {
        switch row.phase {
        case .working, .confirming: true
        default: false
        }
    }

    private var isWarning: Bool {
        switch row.support {
        case .assumed, .unsupported: true
        default: false
        }
    }

    @ViewBuilder private var phaseView: some View {
        switch row.phase {
        case .idle, .working:
            EmptyView()
        case .confirming(let preview, let changed):
            IntegrationConfirmation(
                preview: preview, changed: changed,
                apply: { Task { await model.confirm(row.id) } },
                cancel: { model.cancel(row.id) })
        case .applied(let action, let result):
            Text(verbatim: IntegrationText.applied(action, result))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .failed(let message):
            Label {
                Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.caption)
        }
    }
}

/// The diff to confirm: each file's summary and unified diff, then Apply / Cancel.
struct IntegrationConfirmation: View {
    let preview: IntegrationPreview
    let changed: Bool
    let apply: @MainActor () -> Void
    let cancel: @MainActor () -> Void
    @State private var diffWindows = IntegrationDiffWindowPresenter()

    var body: some View {
        VStack(alignment: .leading, spacing: IntegrationMetrics.lineSpacing) {
            if changed {
                Label {
                    Text(verbatim: IntegrationText.string("agentsSessions.integration.changed"))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .font(.caption)
            }
            Text(verbatim: IntegrationText.string("agentsSessions.integration.review"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(preview.files, id: \.diff.path) { file in
                Text(verbatim: file.diff.summary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                let summary = IntegrationDiffSummary(file: file)
                if summary.isShort {
                    inlineDiff(file)
                } else {
                    summaryView(summary, file: file)
                }
            }
            HStack {
                Spacer()
                Button(action: cancel) {
                    Text(verbatim: IntegrationText.string("agentsSessions.integration.cancel"))
                }
                .keyboardShortcut(.cancelAction)
                Button(action: apply) {
                    Text(verbatim: IntegrationText.string("agentsSessions.integration.apply"))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .onDisappear { diffWindows.closeAll() }
    }

    /// A short diff, shown whole in the window.
    private func inlineDiff(_ file: IntegrationFileChange) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(verbatim: file.unifiedDiff)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(IntegrationMetrics.diffPadding)
        }
        .frame(maxHeight: IntegrationMetrics.diffMaxHeight)
        .background(
            .quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: IntegrationMetrics.diffCornerRadius)
        )
        .accessibilityLabel(Text(verbatim: file.diff.summary))
    }

    /// A long diff: a few plain lines and a button to the whole diff in its own window.
    private func summaryView(_ summary: IntegrationDiffSummary, file: IntegrationFileChange) -> some View {
        VStack(alignment: .leading, spacing: IntegrationMetrics.lineSpacing) {
            ForEach(Array(IntegrationText.summaryLines(summary).enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                let path = (file.diff.path.path as NSString).abbreviatingWithTildeInPath
                diffWindows.present(
                    title: IntegrationText.format("agentsSessions.integration.summary.window.title", path),
                    diff: file.unifiedDiff, key: file.diff.path.path)
            } label: {
                Text(verbatim: IntegrationText.string("agentsSessions.integration.summary.viewFull"))
            }
        }
    }
}
