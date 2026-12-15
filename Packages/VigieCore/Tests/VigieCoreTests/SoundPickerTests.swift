import Foundation
import ModuleKit
import Testing

@testable import VigieCore

/// Settings › Sounds picker: value forms, the macOS sounds listing, defaults and fallbacks, the pane model.
@MainActor @Suite(.serialized) struct SoundPickerTests {
    /// A folder standing for the macOS sounds folder.
    private func systemFolder(_ files: [String]) throws -> URL {
        let dir = makeTempDirectory()
        for file in files { try Data([0]).write(to: dir.appendingPathComponent(file)) }
        return dir
    }

    private func catalog(system: URL) -> SoundCatalog {
        SoundCatalog(
            builtIns: ["blocked", "failed", "done", "warn"].map { SoundCatalog.BuiltIn(name: $0, label: "x") },
            systemSounds: SystemSoundLibrary(directory: system), locate: { URL(fileURLWithPath: "/builtin/\($0).wav") })
    }

    private func alert(_ kind: String) -> ActiveAlert {
        ActiveAlert(
            id: UUID(), module: "time", event: NotifierEvent(kind: kind, severity: .info, title: "x"),
            outputs: [.sound], postedAt: Date())
    }

    // MARK: Value forms

    @Test func valueFormsRoundTrip() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let forms: [(raw: String, value: SoundValue)] = [
            ("off", .off),
            ("builtin:warn", .builtIn("warn")),
            ("system:Glass", .system("Glass")),
            ("system:Sosumi 2", .system("Sosumi 2")),
            ("file:/tmp/a.aiff", .file(URL(fileURLWithPath: "/tmp/a.aiff"))),
            ("file:~/Sounds/a.aiff", .file(URL(fileURLWithPath: home + "/Sounds/a.aiff"))),
        ]
        for form in forms {
            #expect(SoundValue(form.raw) == form.value, "\(form.raw)")
            #expect(SoundValue(form.value.raw) == form.value, "\(form.raw)")
            #expect(form.value.raw == form.raw, "\(form.raw)")
        }
    }

    @Test func oldValuesKeepWorking() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(SoundValue("off") == .off)
        #expect(SoundValue("builtin:blocked") == .builtIn("blocked"))
        #expect(SoundValue("/tmp/a.aiff") == .file(URL(fileURLWithPath: "/tmp/a.aiff")))
        #expect(SoundValue("~/Sounds/a.aiff") == .file(URL(fileURLWithPath: home + "/Sounds/a.aiff")))
        #expect(SoundValue("bundled:warn") == .builtIn("warn"))
        #expect(SoundValue("bundled:warn").raw == "builtin:warn")
    }

    @Test func badNewFormsAreInvalid() {
        for raw in ["system:", "system:../x", "system:a/b", "file:", "file:relative.aiff", "bundled:", "other:x"] {
            #expect(SoundValue(raw) == .invalid(raw), "\(raw)")
        }
    }

    @Test func oldConfigLoadsUnchanged() async throws {
        let fixture = ConfigFixture()
        let (store, _) = try await fixture.makeStore(
            manifests: [],
            config: "[sounds]\nblocked = \"builtin:warn\"\nfailed = \"~/a.aiff\"\ndone = \"/tmp/b.wav\"\n")
        let settings = SoundSettings.read(from: store)
        #expect(settings.values["blocked"] == "builtin:warn")
        #expect(settings.values["failed"] == "~/a.aiff")
        #expect(settings.values["done"] == "/tmp/b.wav")
        #expect(settings.value(for: "failed") == SoundValue("~/a.aiff"))
        // The three kinds that were off stay off in the stored defaults (SPEC §10.2).
        for key in ["timer_end", "break_reminder", "calendar_reminder"] {
            #expect(settings.values[key] == "off", "\(key)")
        }
        store.stop()
    }

    // MARK: Listing

    @Test func listsOnlyAudioFilesSortedWithoutExtensions() throws {
        let dir = try systemFolder(["Zeta.aiff", "alpha.wav", "Glass.aiff", "Ping.m4a", "notes.txt", ".hidden.aiff"])
        let library = SystemSoundLibrary(directory: dir)
        #expect(library.names() == ["alpha", "Glass", "Ping", "Zeta"])
        #expect(library.url(for: "Glass")?.lastPathComponent == "Glass.aiff")
        #expect(library.url(for: "notes") == nil)
        #expect(SystemSoundLibrary(directory: dir.appendingPathComponent("missing")).names().isEmpty)
    }

    // MARK: Defaults and fallbacks

    @Test func defaultsAreDistinctPerKind() {
        let keys = ["timer_end", "break_reminder", "calendar_reminder"]
        let defaults = keys.map { SoundTable.defaultValue(for: $0) }
        #expect(defaults == [.system("Ping"), .system("Glass"), .system("Hero")])
        #expect(Set(defaults).count == 3)
        for key in SoundTable.allSoundKeys {
            #expect(!SoundTable.defaultValue(for: key).isOff)
            #expect(SoundCatalog.bundled.builtIn(named: SoundTable.naturalBuiltIn(for: key)) != nil, "\(key)")
        }
        #expect(SoundTable.defaultValue(for: "blocked") == .builtIn("blocked"))
        #expect(SoundTable.defaultValue(for: "quota_warning") == .builtIn("warn"))
    }

    @Test func missingSystemSoundFallsBackToTheDefaultThenTheBundledSound() async throws {
        let notifier = SetupRecordingNotifier()
        let reporter = SoundProblemReporter(notifier: notifier, log: testLogger)
        let player = FakeSoundPlayer()
        var settings = SoundSettings(enabled: true, values: ["timer_end": "system:Ping"])

        // The chosen system sound is gone, the kind's default (Ping) is the same file: the bundled sound plays.
        let empty = try systemFolder([])
        let sink = NotifierSoundSink(
            config: { settings }, player: player, catalog: catalog(system: empty), onProblem: reporter.report,
            onRecovered: reporter.clear(key:), log: testLogger)
        sink.play(for: alert("time.timer_end"))
        await sink.pending?.value
        sink.play(for: alert("time.timer_end"))
        await sink.pending?.value
        #expect(player.played.map(\.path) == ["/builtin/done.wav", "/builtin/done.wav"])
        #expect(notifier.events.count == 1)
        #expect(notifier.events.first?.title == "System sound for sounds.timer_end not found: Ping")
        #expect(notifier.events.first?.category == "SOUND")

        // A chosen sound that is gone while the default exists: the default plays.
        settings.values["timer_end"] = "system:Basso"
        let folder = try systemFolder(["Ping.aiff"])
        let second = NotifierSoundSink(
            config: { settings }, player: player, catalog: catalog(system: folder),
            onProblem: reporter.report, onRecovered: reporter.clear(key:), log: testLogger)
        second.play(for: alert("time.timer_end"))
        await second.pending?.value
        #expect(player.played.last?.lastPathComponent == "Ping.aiff")
    }

    @Test func missingChosenFileFallsBackAndReportsOnce() async throws {
        let notifier = SetupRecordingNotifier()
        let reporter = SoundProblemReporter(notifier: notifier, log: testLogger)
        let player = FakeSoundPlayer()
        let settings = SoundSettings(
            enabled: true, values: ["calendar_reminder": "file:/nonexistent/vigie/chime.aiff"])
        let folder = try systemFolder(["Hero.aiff"])
        let sink = NotifierSoundSink(
            config: { settings }, player: player, catalog: catalog(system: folder), onProblem: reporter.report,
            onRecovered: reporter.clear(key:), log: testLogger)
        for _ in 0..<2 {
            sink.play(for: alert("calendar.reminder"))
            await sink.pending?.value
        }
        #expect(player.played.map(\.lastPathComponent) == ["Hero.aiff", "Hero.aiff"])
        #expect(notifier.events.count == 1)
        #expect(
            notifier.events.first?.title
                == "Sound file for sounds.calendar_reminder not found: /nonexistent/vigie/chime.aiff")
        #expect(reporter.openKeys == ["calendar_reminder"])
    }

    @Test func offAndDisabledStayQuietWithoutAFallback() async throws {
        let player = FakeSoundPlayer()
        var settings = SoundSettings(enabled: true, values: ["break_reminder": "off"])
        let sink = NotifierSoundSink(
            config: { settings }, player: player, catalog: catalog(system: try systemFolder([])), log: testLogger)
        sink.play(for: alert("time.break_reminder"))
        settings.values["break_reminder"] = "system:Glass"
        settings.enabled = false
        sink.play(for: alert("time.break_reminder"))
        #expect(player.played.isEmpty)
    }

    // MARK: Pane model

    @Test func paneListsEverySoundKeyWithAllThreeGroups() async throws {
        let h = try await SettingsHarness()
        let folder = try systemFolder(["Glass.aiff", "Hero.aiff", "Ping.aiff", "readme.txt"])
        let model = SoundsPaneModel(
            configStore: h.store, player: FakeSoundPlayer(), catalog: catalog(system: folder))
        #expect(model.keys == SoundTable.allSoundKeys)
        #expect(model.keys.count == 7)
        for key in model.keys {
            let content = model.pickerContent(for: key)
            #expect(content.vigieSounds.map(\.value) == ["blocked", "failed", "done", "warn"].map { .builtIn($0) })
            #expect(content.systemSounds.map(\.title) == ["Glass", "Hero", "Ping"])
            #expect(content.systemSounds.map(\.value) == [.system("Glass"), .system("Hero"), .system("Ping")])
        }
        // The three kinds that were off show their default once switched on.
        for (key, name) in [("timer_end", "Ping"), ("break_reminder", "Glass"), ("calendar_reminder", "Hero")] {
            #expect(model.value(for: key) == .off)
            #expect(model.displayedValue(for: key) == .system(name))
            await model.setOn(key, true)
            #expect(h.configText().contains("\(key) = \"system:\(name)\""))
        }
        await h.tearDown()
    }

    @Test func pickWritesAllFormsAndOffAndPreviews() async throws {
        let h = try await SettingsHarness()
        let player = FakeSoundPlayer()
        let folder = try systemFolder(["Glass.aiff"])
        let model = SoundsPaneModel(configStore: h.store, player: player, catalog: catalog(system: folder))

        await model.pick("blocked", tag: "system:Glass")
        #expect(h.configText().contains("blocked = \"system:Glass\""))
        await model.pick("blocked", tag: "builtin:warn")
        #expect(h.configText().contains("blocked = \"builtin:warn\""))
        #expect(player.played.map(\.lastPathComponent) == ["Glass.aiff", "warn.wav"])

        // A chosen file is previewed too, and stored as `file:`; the picker lists it as the current value.
        let chosen = folder.appendingPathComponent("Glass.aiff")
        model.chooseFile = { chosen.path }
        await model.chooseFile(for: "failed")
        #expect(h.configText().contains("failed = \"file:\(chosen.path)\""))
        #expect(model.pickerContent(for: "failed").current?.title == "Glass.aiff")
        #expect(player.played.count == 3)

        // Off writes "off" and plays nothing.
        await model.pick("failed", tag: "off")
        #expect(h.configText().contains("failed = \"off\""))
        #expect(player.played.count == 3)
        #expect(model.errors.isEmpty)
        await h.tearDown()
    }

    @Test func previewIgnoresTheGlobalSwitchAndFallsBackWhenTheSoundIsGone() async throws {
        let h = try await SettingsHarness()
        let player = FakeSoundPlayer()
        let folder = try systemFolder(["Hero.aiff"])
        let model = SoundsPaneModel(configStore: h.store, player: player, catalog: catalog(system: folder))
        await model.setEnabled(false)
        await model.preview("calendar_reminder")
        #expect(player.played.map(\.lastPathComponent) == ["Hero.aiff"])

        await model.select("calendar_reminder", .file(URL(fileURLWithPath: "/nonexistent/vigie/x.aiff")))
        await model.preview("calendar_reminder")
        #expect(player.played.map(\.lastPathComponent) == ["Hero.aiff", "Hero.aiff"])
        #expect(
            model.errors["calendar_reminder"]
                == "Sound file for sounds.calendar_reminder not found: /nonexistent/vigie/x.aiff")
        await h.tearDown()
    }

    @Test func newPaneStringsAreInTheCatalog() {
        for key in [
            "sounds.group.vigie", "sounds.group.system", "sounds.off", "vigiecore.setup.title.soundSystemMissing",
        ] {
            #expect(SettingsText.string(key) != key, "\(key)")
        }
        #expect(SettingsText.string("sounds.group.vigie") == "Vigie Sounds")
        #expect(SettingsText.string("sounds.group.system") == "macOS System Sounds")
    }
}

/// A FIFO or device named as a sound file must never reach `AVAudioPlayer`, which would block opening it.
@Suite struct SoundSpecialFileTests {
    func makeFIFO() throws -> (folder: URL, fifo: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vigie-sound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fifo = folder.appendingPathComponent("ding.aiff")
        guard mkfifo(fifo.path, 0o644) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return (folder, fifo)
    }

    @Test func aFIFOIsUnreadableAndFallsBack() throws {
        let (folder, fifo) = try makeFIFO()
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = SoundCatalog.bundled
        #expect(catalog.resolve(.file(fifo)) == .problem(.unreadable(fifo.path)))
        guard case .fallback(_, let reason) = catalog.resolve(.file(fifo), forKey: "blocked") else {
            Issue.record("expected a fallback")
            return
        }
        #expect(reason == .unreadable(fifo.path))
    }

    @Test func thePlayerRefusesAFIFOWithoutOpeningIt() async throws {
        let (folder, fifo) = try makeFIFO()
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: (any Error).self) { try await AVAudioPlayerSoundPlayer().play(url: fifo) }
    }
}
