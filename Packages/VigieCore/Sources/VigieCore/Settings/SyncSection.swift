import AppKit
import Observation
import SwiftUI

/// Settings › Sync (Story 16.2, FR102): the iCloud toggle with its status (`OFF`, `ON · <root>`,
/// `UNAVAILABLE · iCloud Drive is off`), an inline confirmation before turning on or off, errors inline,
/// `Reveal in Finder` while on, and the note that per-Mac settings and secrets never sync. Every change goes
/// through ``SyncController`` (AD-12).
@MainActor @Observable
public final class SyncPaneModel {
    public enum Status: Equatable, Sendable {
        case off
        case on(String)
        case unavailable
    }

    @ObservationIgnored public let controller: SyncController
    /// Shows a folder in Finder. Tests replace it.
    @ObservationIgnored var reveal: @MainActor (URL) -> Void
    /// The checked change waiting for confirmation.
    public private(set) var pending: SyncPlan?
    public private(set) var error: String?
    /// What the last change did for the user to know: where this Mac's settings were backed up (Story 16.4).
    public private(set) var result: String?
    public private(set) var isWorking = false
    /// The review of differing keys is open (Story 16.4).
    public private(set) var isReviewing = false
    /// Per key, whose value the merge takes; a key not listed takes iCloud's.
    public private(set) var selections: [ConfigKeyPath: ConfigDifference.Side] = [:]
    /// iCloud Drive availability, re-checked by ``refresh()`` and before each change.
    public private(set) var isAvailable: Bool

    public init(controller: SyncController) {
        self.controller = controller
        reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        isAvailable = controller.isAvailable
    }

    public func refresh() {
        let available = controller.isAvailable
        if available != isAvailable { isAvailable = available }
    }

    public var status: Status {
        if controller.isOn { return .on(controller.environment.abbreviatingHome(controller.rootURL)) }
        return isAvailable ? .off : .unavailable
    }

    /// The status line.
    public var statusText: String {
        switch status {
        case .off: SettingsText.string("settings.sync.status.off")
        case .on(let path): SettingsText.format("settings.sync.status.on", path)
        case .unavailable: SettingsText.string("settings.sync.status.unavailable")
        }
    }

    /// The toggle can be turned on only with iCloud Drive; it can always be turned off.
    public var canToggle: Bool { !isWorking && (controller.isOn || isAvailable) }

    /// The toggle: asks for confirmation of the change (the toggle keeps showing the real state until then).
    public func request(_ on: Bool) async {
        guard !isWorking, on != controller.isOn else { return }
        refresh()
        do throws(SyncError) {
            pending = try await on ? controller.planTurnOn() : controller.planTurnOff()
            error = nil
            result = nil
            isReviewing = false
            selections = [:]
        } catch {
            pending = nil
            self.error = error.errorDescription
        }
    }

    /// The confirmation sentence of ``pending``.
    public var confirmationText: String? {
        guard let pending else { return nil }
        var text = SettingsText.string(pending.turnsOn ? "settings.sync.confirm.on" : "settings.sync.confirm.off")
        if pending.turnsOn, pending.adoptsConfig || pending.adoptsNotes {
            text += " " + SettingsText.string("settings.sync.confirm.adopt")
        }
        if let difference = pending.difference {
            let key =
                pending.turnsOn
                ? (difference.iCloudIsDefault ? "settings.sync.choice.textDefault" : "settings.sync.choice.text")
                : "settings.sync.choiceOff.text"
            text = SettingsText.format(key, difference.entries.count)
        }
        if pending.backsUpConfig {
            let folder = controller.environment.abbreviatingHome(pending.backupsFolder)
            text += " " + SettingsText.format("settings.sync.confirm.backup", folder)
        }
        return text
    }

    /// One row of the review: a differing key with display texts (a sensitive value is never shown).
    public struct ReviewRow: Identifiable, Equatable, Sendable {
        public let id: String
        public let path: ConfigKeyPath
        public let thisMac: String
        public let iCloud: String
        public let canChoose: Bool
    }

    /// The differing keys of ``pending``, with texts ready to show.
    public var reviewRows: [ReviewRow] {
        (pending?.difference?.entries ?? []).map { entry in
            func text(_ value: String?) -> String {
                if entry.isSensitive { return SettingsText.string("settings.sync.review.hidden") }
                return value ?? SettingsText.string("settings.sync.review.notSet")
            }
            return ReviewRow(
                id: entry.id, path: entry.path, thisMac: text(entry.thisMacText), iCloud: text(entry.iCloudText),
                canChoose: entry.canChoose)
        }
    }

    public func side(for path: ConfigKeyPath) -> ConfigDifference.Side { selections[path] ?? .iCloud }

    /// Sets whose value a key takes in the merge. Ignored for a key that cannot be chosen.
    public func choose(_ side: ConfigDifference.Side, for path: ConfigKeyPath) {
        guard pending?.difference?.entries.first(where: { $0.path == path })?.canChoose == true else { return }
        selections[path] = side
    }

    public func startReview() {
        guard pending?.needsChoice == true else { return }
        isReviewing = true
    }

    public func endReview() {
        isReviewing = false
    }

    /// Applies the pending plan with the user's choice: use iCloud's settings, or upload this Mac's.
    public func resolve(_ resolution: SyncResolution) async {
        await run(resolution)
    }

    /// Applies the per-key choices of the review.
    public func applyReview() async {
        await run(.merge(selections))
    }

    public func confirm() async {
        await run(nil)
    }

    private func run(_ resolution: SyncResolution?) async {
        guard let plan = pending, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do throws(SyncError) {
            try await controller.apply(plan, resolution: resolution)
            error = nil
            result = controller.lastBackupFolder.map {
                SettingsText.format("settings.sync.result.backup", controller.environment.abbreviatingHome($0))
            }
        } catch {
            self.error = error.errorDescription
        }
        pending = nil
        isReviewing = false
        selections = [:]
        refresh()
    }

    public func cancel() {
        pending = nil
        isReviewing = false
        selections = [:]
    }

    public func revealInFinder() {
        reveal(controller.rootURL)
    }
}

/// The Sync pane's content.
struct SyncSection: View {
    let model: SyncPaneModel

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(
                    isOn: Binding(get: { model.controller.isOn }, set: { value in Task { await model.request(value) } })
                ) {
                    Text(CoreSettings.label("config.sync.icloud"))
                    Text(verbatim: model.statusText)
                        .textSelection(.enabled)
                }
                .disabled(!model.canToggle)
            }
            if case .on = model.status {
                Button {
                    model.revealInFinder()
                } label: {
                    Text(SettingsText.resource("settings.sync.reveal"))
                }
            }
            if let text = model.confirmationText {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.pending?.needsChoice == true {
                        SyncChoiceView(model: model)
                    } else {
                        HStack {
                            Spacer()
                            Button {
                                model.cancel()
                            } label: {
                                Text(SettingsText.resource("settings.sync.cancel"))
                            }
                            Button {
                                Task { await model.confirm() }
                            } label: {
                                Text(
                                    SettingsText.resource(
                                        model.pending?.turnsOn == true
                                            ? "settings.sync.confirm.onButton" : "settings.sync.confirm.offButton"))
                            }
                            .keyboardShortcut(.defaultAction)
                        }
                        .disabled(model.isWorking)
                    }
                }
            }
            if let result = model.result {
                Text(verbatim: result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let error = model.error {
                Text(verbatim: error).foregroundStyle(.red)
            }
        } footer: {
            Text(SettingsText.resource("settings.sync.note"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The choice shown when this Mac's settings and iCloud's differ (Story 16.4): three actions, or the per-key
/// review that merges them.
struct SyncChoiceView: View {
    let model: SyncPaneModel

    var body: some View {
        if model.isReviewing {
            review
        } else {
            actions
        }
    }

    private var actions: some View {
        HStack {
            Button {
                model.cancel()
            } label: {
                Text(SettingsText.resource("settings.sync.cancel"))
            }
            Spacer()
            Button {
                model.startReview()
            } label: {
                Text(SettingsText.resource("settings.sync.choice.review"))
            }
            Button {
                Task { await model.resolve(.uploadThisMac) }
            } label: {
                Text(
                    SettingsText.resource(
                        model.pending?.turnsOn == false
                            ? "settings.sync.choiceOff.keepThisMac" : "settings.sync.choice.upload"))
            }
            .keyboardShortcut(model.pending?.defaultResolution == .uploadThisMac ? .defaultAction : nil)
            Button {
                Task { await model.resolve(.useICloud) }
            } label: {
                Text(
                    SettingsText.resource(
                        model.pending?.turnsOn == false
                            ? "settings.sync.choiceOff.keepICloud" : "settings.sync.choice.useICloud"))
            }
            .keyboardShortcut(model.pending?.defaultResolution == .useICloud ? .defaultAction : nil)
        }
        .disabled(model.isWorking)
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.reviewRows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: row.path.description)
                                .font(.system(.caption, design: .monospaced))
                            HStack(alignment: .firstTextBaseline) {
                                valueColumn("settings.sync.review.thisMac", row.thisMac)
                                valueColumn("settings.sync.review.iCloud", row.iCloud)
                                Picker(
                                    selection: Binding(
                                        get: { model.side(for: row.path) },
                                        set: { model.choose($0, for: row.path) })
                                ) {
                                    Text(SettingsText.resource("settings.sync.review.thisMac")).tag(
                                        ConfigDifference.Side.thisMac)
                                    Text(SettingsText.resource("settings.sync.review.iCloud")).tag(
                                        ConfigDifference.Side.iCloud)
                                } label: {
                                    Text(
                                        verbatim: SettingsText.format(
                                            "settings.sync.review.pick", row.path.description))
                                }
                                .pickerStyle(.radioGroup)
                                .labelsHidden()
                                .disabled(!row.canChoose)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 260)
            HStack {
                Button {
                    model.endReview()
                } label: {
                    Text(SettingsText.resource("settings.sync.review.back"))
                }
                Spacer()
                Button {
                    Task { await model.applyReview() }
                } label: {
                    Text(SettingsText.resource("settings.sync.review.apply"))
                }
                .keyboardShortcut(.defaultAction)
            }
            .disabled(model.isWorking)
        }
    }

    private func valueColumn(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(SettingsText.resource(title))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
