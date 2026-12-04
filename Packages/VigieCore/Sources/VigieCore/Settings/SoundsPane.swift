import AppKit
import ModuleKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import VigieUI

/// Settings › Sounds (Story 10.2, UX-DR72, UX-DR74): the global switch, then per sound event an on/off switch, a
/// picker (Off, Vigie Sounds, macOS System Sounds, the current custom file, `Choose a file…`) and a preview that
/// also plays when an entry is picked. Every change writes `[sounds]` through `ConfigStore` (`"off"`,
/// `"builtin:<name>"`, `"system:<name>"` or `"file:<path>"`).
@MainActor @Observable
public final class SoundsPaneModel {
    @ObservationIgnored public let configStore: ConfigStore
    /// Preview output; the App passes the player the ``NotifierSoundSink`` uses.
    @ObservationIgnored public var player: any SoundPlayer
    @ObservationIgnored public let catalog: SoundCatalog
    /// Asks for a sound file; returns its path (`~` abbreviated) or nil when cancelled.
    @ObservationIgnored var chooseFile: @MainActor () async -> String?
    /// Inline error per key (a refused write or a preview that cannot play).
    public private(set) var errors: [String: String] = [:]
    /// The last value a key had before it was switched off in this window.
    @ObservationIgnored private var remembered: [String: SoundValue] = [:]

    public init(
        configStore: ConfigStore, player: any SoundPlayer = AVAudioPlayerSoundPlayer(),
        catalog: SoundCatalog = .bundled
    ) {
        self.configStore = configStore
        self.player = player
        self.catalog = catalog
        chooseFile = SoundsPaneModel.openPanel
    }

    /// One picker entry: the value it writes and the title it shows.
    public struct Entry: Identifiable, Hashable, Sendable {
        public let value: SoundValue
        public let title: String
        public var id: String { value.raw }
    }

    /// What the picker of one event lists, after Off: the Vigie Sounds, the macOS System Sounds found now, and the
    /// current value when it is in neither list (a chosen file, a missing system sound, a value to fix).
    public struct PickerContent: Sendable {
        public let vigieSounds: [Entry]
        public let systemSounds: [Entry]
        public let current: Entry?
    }

    /// The events listed, in order: the seven sound events, calendar reminder last (Story 13.4).
    public var keys: [String] { SoundTable.settingsKeys }

    public var isEnabled: Bool { configStore.value(SoundSettings.path("enabled"), as: Bool.self) ?? false }

    public func value(for key: String) -> SoundValue {
        SoundValue(configStore.value(SoundSettings.path(key), as: String.self) ?? "off")
    }

    public func isOn(_ key: String) -> Bool { !value(for: key).isOff }

    /// What the picker shows: the value, or while off the value switching on would restore.
    public func displayedValue(for key: String) -> SoundValue {
        let current = value(for: key)
        return current.isOff ? restoreValue(for: key) : current
    }

    public func setEnabled(_ on: Bool) async {
        await write("enabled", .bool(on))
    }

    public func setOn(_ key: String, _ on: Bool) async {
        if on {
            await select(key, restoreValue(for: key))
        } else {
            let current = value(for: key)
            if !current.isOff { remembered[key] = current }
            await select(key, .off)
        }
    }

    public func select(_ key: String, _ value: SoundValue) async {
        await write(key, .string(value.raw))
    }

    /// `Choose a file…`: writes the chosen path as `file:<path>` and previews it; cancelling writes nothing.
    public func chooseFile(for key: String) async {
        guard let path = await chooseFile() else { return }
        await pick(key, tag: SoundValue("file:" + path).raw)
    }

    /// The picker's entries for `key`. The system sounds are listed from the folder each time.
    public func pickerContent(for key: String) -> PickerContent {
        let vigie = catalog.builtIns.map { Entry(value: .builtIn($0.name), title: String(localized: $0.label)) }
        let system = catalog.systemSounds.names().map { Entry(value: .system($0), title: $0) }
        let current = value(for: key)
        let listed = Set((vigie + system).map(\.value))
        let extra: Entry?
        switch current {
        case .off: extra = nil
        case .file(let url): extra = Entry(value: current, title: url.lastPathComponent)
        case .system(let name): extra = listed.contains(current) ? nil : Entry(value: current, title: name)
        case .invalid(let raw): extra = Entry(value: current, title: raw)
        case .builtIn(let name): extra = listed.contains(current) ? nil : Entry(value: current, title: name)
        }
        return PickerContent(vigieSounds: vigie, systemSounds: system, current: extra)
    }

    /// A picker choice (`SoundValue.raw`): Off switches the event off, anything else is written and previewed.
    public func pick(_ key: String, tag: String) async {
        let picked = SoundValue(tag)
        if picked.isOff {
            await setOn(key, false)
            return
        }
        await select(key, picked)
        if errors[key] == nil { await play(picked, key: key) }
    }

    /// Plays the shown sound through the alert player. Previews ignore the global sounds switch.
    public func preview(_ key: String) async {
        await play(displayedValue(for: key), key: key)
    }

    private func play(_ value: SoundValue, key: String) async {
        let resolution = catalog.resolve(value, forKey: key)
        switch resolution {
        case .silent:
            return
        case .problem(let reason):
            errors[key] = SoundProblemText.title(SoundProblem(key: key, reason: reason))
        case .fallback(let url, let reason):
            // The chosen sound is gone: play what the alert would play and say why.
            errors[key] = SoundProblemText.title(SoundProblem(key: key, reason: reason))
            _ = try? await player.play(url: url)
        case .play(let url):
            do {
                try await player.play(url: url)
                errors[key] = nil
            } catch {
                errors[key] = SoundProblemText.title(SoundProblem(key: key, reason: .unreadable(url.path)))
            }
        }
    }

    private func restoreValue(for key: String) -> SoundValue {
        remembered[key] ?? SoundTable.defaultValue(for: key)
    }

    private func write(_ key: String, _ value: ConfigResolvedValue) async {
        do throws(ConfigError) {
            try await configStore.set(SoundSettings.path(key), to: value)
            errors[key] = nil
        } catch {
            errors[key] = SettingWriteError(error).errorDescription
        }
    }

    /// An audio-file `NSOpenPanel`.
    static func openPanel() async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.audio]
        panel.prompt = SettingsText.string("sounds.chooseFile.prompt")
        let response = await panel.begin()
        guard response == .OK, let url = panel.url else { return nil }
        return (url.path as NSString).abbreviatingWithTildeInPath
    }
}

/// The Sounds pane's sections inside the Settings `Form`.
struct SoundsPaneContent: View {
    let controller: SettingsController

    var body: some View {
        let model = controller.sounds
        Section {
            if let row = controller.rowModel(for: SoundSettings.path("enabled")) { SettingRow(row) }
        }
        Section {
            ForEach(model.keys, id: \.self) { key in
                SoundEventRow(model: model, key: key)
            }
        } footer: {
            Text(SettingsText.resource("sounds.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .disabled(!model.isEnabled)
    }
}

/// One sound event: label, picker, preview, on/off.
struct SoundEventRow: View {
    let model: SoundsPaneModel
    let key: String

    private static let chooseTag = "\u{0}choose"

    var body: some View {
        let isOn = model.isOn(key)
        let content = model.pickerContent(for: key)
        LabeledContent {
            HStack {
                Picker(selection: selection(model.value(for: key))) {
                    Text(SettingsText.resource("sounds.off")).tag(SoundValue.off.raw)
                    Divider()
                    Section {
                        ForEach(content.vigieSounds) { entry in Text(verbatim: entry.title).tag(entry.id) }
                    } header: {
                        Text(SettingsText.resource("sounds.group.vigie"))
                    }
                    if !content.systemSounds.isEmpty {
                        Section {
                            ForEach(content.systemSounds) { entry in Text(verbatim: entry.title).tag(entry.id) }
                        } header: {
                            Text(SettingsText.resource("sounds.group.system"))
                        }
                    }
                    if let current = content.current {
                        Divider()
                        Text(verbatim: current.title).tag(current.id)
                    }
                    Divider()
                    Text(SettingsText.resource("sounds.chooseFile")).tag(Self.chooseTag)
                } label: {
                    Text(CoreSettings.label("config.sounds.\(key)"))
                }
                .labelsHidden()
                .fixedSize()
                Button {
                    Task { await model.preview(key) }
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.borderless)
                .help(Text(SettingsText.resource("sounds.preview")))
                .accessibilityLabel(Text(SettingsText.resource("sounds.preview")))
                Toggle(
                    isOn: Binding(get: { isOn }, set: { on in Task { await model.setOn(key, on) } })
                ) {
                    Text(CoreSettings.label("config.sounds.\(key)"))
                }
                .labelsHidden()
                .toggleStyle(.switch)
            }
        } label: {
            Text(CoreSettings.label("config.sounds.\(key)"))
            if let error = model.errors[key] {
                Text(verbatim: error).foregroundStyle(.red)
            }
        }
    }

    private func selection(_ current: SoundValue) -> Binding<String> {
        Binding(
            get: { current.raw },
            set: { tag in
                if tag == Self.chooseTag {
                    Task { await model.chooseFile(for: key) }
                } else {
                    Task { await model.pick(key, tag: tag) }
                }
            })
    }
}
