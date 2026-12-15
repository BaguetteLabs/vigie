import AppKit
import Foundation
@_spi(Host) import ModuleKit
import SwiftUI
import Testing
import VigieUI

@testable import Notes

/// The debounce wait under test control: each `sleep` waits until ``release()``.
final class ManualSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var pending: Int { lock.withLock { waiters.count } }

    func sleep(_ duration: Duration) async throws {
        await withCheckedContinuation { continuation in lock.withLock { waiters.append(continuation) } }
    }

    func release() {
        let waiters = lock.withLock {
            let all = self.waiters
            self.waiters = []
            return all
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// A clock that moves one second per reading.
final class Ticks: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// Story 15.3: the floating notes panel.
@MainActor @Suite struct NotesPanelTests {
    let temp = TempNotes()
    let key = SyncedKey.random()
    let sleeper = ManualSleeper()
    let opened = Date(timeIntervalSince1970: 1_800_000_000)

    func waitFor(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func start(
        ready: Bool = true, settings: [String: any SettingValue] = [:], ubiquitous: Bool = false,
        storeClock: (@Sendable () -> Date)? = nil
    ) async throws -> (NotesModule, FakeModuleContext) {
        try temp.create()
        let storage = FakeStorage()
        storage.folder = temp.folder
        let context = FakeModuleContext(
            settings: settings, storage: storage, notesKey: ready ? FakeSyncedKeyStore(key: key) : FakeSyncedKeyStore())
        let sleeper = sleeper
        let opened = opened
        let module = NotesModule(
            makeStore: { folder, key, _ in
                NoteStore(
                    folder: folder, key: key, io: NoteFileIO(deletion: .remove), watcher: nil,
                    now: storeClock ?? { opened })
            },
            isUbiquitous: { _ in ubiquitous },
            now: { opened },
            panelSleep: { try await sleeper.sleep($0) })
        try await module.start(context: context)
        return (module, context)
    }

    func intent() -> UserIntent { UserIntent(issuedAt: Date()) }

    // MARK: Hotkey

    @Test func theHotkeyIsNotesOpenWithTheSettingAsItsShortcut() async throws {
        let (module, context) = try await start(ready: false)
        #expect(context.fakeHotkeys.names == ["open"])
        #expect(context.fakeHotkeys.defaults == ["opt+cmd+n"])
        #expect(NotesModule.staticManifest.settings.first?.kind == .hotkey(default: "opt+cmd+n"))
        try await context.fakeSettings.set("ctrl+cmd+j", for: "hotkey")
        await waitFor { context.fakeHotkeys.names.count == 2 }
        #expect(context.fakeHotkeys.defaults.last == "ctrl+cmd+j")
        #expect(context.fakeHotkeys.cancelled == ["open"])
        try await context.fakeSettings.set("none", for: "hotkey")
        await waitFor { context.fakeHotkeys.names.count == 3 }
        #expect(context.fakeHotkeys.defaults.last == .some(nil))
        await module.stop()
        #expect(context.fakeHotkeys.cancelled.count == 3)
    }

    @Test func pressOpensThePanelWithTheIntentAndPressAgainClosesIt() async throws {
        let (module, context) = try await start()
        let host = context.fakeHost
        let press = intent()
        context.fakeHotkeys.press("open", intent: press)
        #expect(host.panelRequests.count == 1)
        #expect(host.panelRequests.first?.focus == press)
        #expect(host.panel?.id == "notes.panel")
        #expect(host.panel?.size == nil)  // the theme's components.notes-panel size
        #expect(module.isPanelOpen)
        #expect(module.panelSession != nil)
        context.fakeHotkeys.press("open", intent: intent())
        #expect(host.dismissCount == 1)
        #expect(host.panel == nil)
        #expect(!module.isPanelOpen)
        #expect(module.panelSession == nil)
        await module.stop()
    }

    @Test func thePanelOpensOnThePointerScreenByDefault() async throws {
        let (module, context) = try await start()
        module.togglePanel(focus: intent())
        #expect(context.fakeHost.panel?.placement == .pointerScreen)
        await module.stop()
    }

    @Test func openOnChoosesThePanelPlacementAndFallsBackToThePointer() async throws {
        let openOn = try #require(NotesModule.staticManifest.settings.first { $0.key == "open_on" })
        #expect(openOn.kind == .enumeration(options: ["pointer", "active_window"], default: "pointer"))
        for (value, placement) in [
            ("active_window", FloatingPanelPlacement.activeWindowScreen), ("pointer", .pointerScreen),
            ("nonsense", .pointerScreen),
        ] {
            let (module, context) = try await start(settings: ["open_on": value])
            module.togglePanel(focus: intent())
            #expect(context.fakeHost.panel?.placement == placement, "open_on = \(value)")
            await module.stop()
        }
    }

    @Test func aRefusedPanelLeavesNothingOpen() async throws {
        let (module, context) = try await start()
        context.fakeHost.refusesPanels = true
        module.togglePanel(focus: intent())
        #expect(!module.isPanelOpen)
        #expect(module.panelSession == nil)
        await module.stop()
    }

    @Test func escSavesTheNoteAndCloses() async throws {
        let (module, context) = try await start()
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        session.draft = "Staging DB\nhost staging-db.internal"
        context.fakeHost.pressEscape()
        #expect(!module.isPanelOpen)
        await module.panelClose?.value
        let store = try #require(module.store)
        #expect(store.notes.count == 1)
        #expect(store.notes.first?.body == "Staging DB\nhost staging-db.internal")
        #expect(store.notes.first?.title == "Staging DB")
        await module.stop()
    }

    @Test func anEmptyNoteIsNeverWritten() async throws {
        let (module, context) = try await start()
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        session.draft = "   \n"
        sleeper.release()
        await session.save()
        #expect(module.store?.notes.isEmpty == true)
        context.fakeHost.pressEscape()
        await module.panelClose?.value
        #expect(module.store?.notes.isEmpty == true)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: temp.folder.path).allSatisfy { !$0.hasSuffix(".vnote") }
        )
        await module.stop()
    }

    @Test func aClearedNoteIsDeletedOnClose() async throws {
        let (module, context) = try await start()
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        session.draft = "x"
        await session.save()
        #expect(module.store?.notes.count == 1)
        session.draft = ""
        context.fakeHost.dismissFloatingPanel()
        await module.panelClose?.value
        #expect(module.store?.notes.isEmpty == true)
        await module.stop()
    }

    // MARK: Which note

    @Test func aBlankNoteReopensAndIsDeletedWhenStillBlank() async throws {
        let (module, context) = try await start()
        let store = try #require(module.store)
        let empty = try await store.create(body: "")
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        #expect(session.reusedNote)
        #expect(session.noteID == empty.id)
        context.fakeHost.pressEscape()
        await module.panelClose?.value
        #expect(store.notes.isEmpty)
        await module.stop()
    }

    @Test func theNoteToOpenIsTheMostRecentlyEdited() {
        let now = opened
        func note(_ body: String, created: TimeInterval, modified: TimeInterval) -> Note {
            Note(body: body, created: now.addingTimeInterval(created), modified: now.addingTimeInterval(modified))
        }
        let oldCreatedEditedLast = note("a", created: -1000, modified: -10)
        let newCreatedEditedFirst = note("b", created: -100, modified: -500)
        let middle = note("c", created: -500, modified: -200)
        #expect(
            NotesPanelSession.noteToOpen(in: [newCreatedEditedFirst, oldCreatedEditedLast, middle])
                == oldCreatedEditedLast)
        #expect(NotesPanelSession.noteToOpen(in: [middle]) == middle)
        // Same modification time: the more recently created one.
        let tieOld = note("d", created: -900, modified: -50)
        let tieNew = note("e", created: -800, modified: -50)
        #expect(NotesPanelSession.noteToOpen(in: [tieOld, tieNew]) == tieNew)
        // No notes: a new note.
        #expect(NotesPanelSession.noteToOpen(in: []) == nil)
    }

    @Test func thePanelReopensTheLastEditedNoteWithItsText() async throws {
        let ticks = Ticks()
        let opened = opened
        let (module, _) = try await start(storeClock: { opened.addingTimeInterval(Double(ticks.next())) })
        let store = try #require(module.store)
        let first = try await store.create(body: "first note")
        _ = try await store.create(body: "second note")
        try await store.update(first.id, body: "first note, edited")
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        #expect(session.noteID == first.id)
        #expect(session.draft == "first note, edited")
        #expect(session.lastEdited == store.note(first.id)?.modified)
        await module.stop()
    }

    @Test func withoutNotesThePanelStartsANewOne() async throws {
        let (module, _) = try await start()
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        #expect(!session.reusedNote)
        #expect(session.noteID == nil)
        #expect(session.draft.isEmpty)
        await module.stop()
    }

    @Test func startNewNoteSavesTheCurrentNoteAndBeginsAnEmptyOne() async throws {
        let (module, _) = try await start()
        let store = try #require(module.store)
        let existing = try await store.create(body: "keep me")
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        #expect(session.noteID == existing.id)
        session.draft = "keep me, changed"
        await session.startNewNote()
        #expect(session.noteID == nil)
        #expect(session.draft.isEmpty)
        #expect(store.note(existing.id)?.body == "keep me, changed")
        session.draft = "brand new"
        await session.save()
        #expect(store.notes.count == 2)
        // A blank draft is already a new note: nothing changes.
        session.draft = ""
        let before = session.noteID
        await session.startNewNote()
        #expect(session.noteID == before)
        await module.stop()
    }

    // MARK: Live preview

    @Test func theLivePreviewIsOnByDefaultAndFollowsTheSetting() async throws {
        let setting = try #require(NotesModule.staticManifest.settings.first { $0.key == "live_preview" })
        #expect(setting.kind == .bool(default: true))
        let (module, context) = try await start()
        #expect(module.showsLivePreview)
        try await context.fakeSettings.set(false, for: "live_preview")
        await waitFor { !module.showsLivePreview }
        #expect(!module.showsLivePreview)
        try await context.fakeSettings.set(true, for: "live_preview")
        await waitFor { module.showsLivePreview }
        #expect(module.showsLivePreview)
        await module.stop()
    }

    @Test func aPanelOpenedWithTheLivePreviewOffHidesIt() async throws {
        let (module, _) = try await start(settings: ["live_preview": false])
        #expect(!module.showsLivePreview)
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        session.draft = "token ||k7#Qe9||"
        // The secrets are still parsed (copy, reveal); only the list under the editor is hidden.
        #expect(session.secretDocument.secrets.count == 1)
        #expect(!module.showsLivePreview)
        await module.stop()
    }

    // MARK: Focus

    @Test func theEditorIsAskedForKeyboardFocusWhenThePanelOpens() async throws {
        let (module, context) = try await start()
        let press = intent()
        context.fakeHotkeys.press("open", intent: press)
        // Opened by the shortcut: the host gets the live intent (it makes the panel key) and the editor is asked once.
        #expect(context.fakeHost.panelRequests.first?.focus == press)
        let session = try #require(module.panelSession)
        #expect(session.focusRequests == 1)
        session.requestFocus()
        #expect(session.focusRequests == 2)
        await module.stop()
        // A panel opened again gets a fresh request, not the old count.
        try await module.start(context: context)
        module.togglePanel(focus: intent())
        #expect(module.panelSession?.focusRequests == 1)
        await module.stop()
    }

    @Test func aNewNoteAsksForFocusAgain() async throws {
        let session = NotesPanelSession(store: nil, isSynced: false, sleep: { _ in })
        #expect(session.focusRequests == 1)
        await session.startNewNote()  // nothing to start: blank draft and no store
        #expect(session.focusRequests == 1)
    }

    @Test func focusGoesToTheEditableTextViewOfTheWindow() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered,
            defer: true)
        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        let readOnly = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 50))
        readOnly.isEditable = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 60, width: 300, height: 140))
        let editor = NSTextView(frame: scroll.bounds)
        scroll.documentView = editor
        container.addSubview(readOnly)
        container.addSubview(scroll)
        window.contentView = container
        #expect(EditorFocus.editor(in: container) === editor)
        #expect(EditorFocus.focus(in: window))
        #expect(window.firstResponder === editor)
        let empty = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless], backing: .buffered,
            defer: true)
        #expect(!EditorFocus.focus(in: empty))
    }

    // MARK: Autosave

    @Test func autosaveWaitsForTheDebounceAndWritesTheLastDraftOnce() async throws {
        let (module, _) = try await start()
        module.togglePanel(focus: intent())
        let session = try #require(module.panelSession)
        let store = try #require(module.store)
        session.draft = "a"
        session.draft = "ab"
        session.draft = "abc"
        await waitFor { sleeper.pending == 3 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(store.notes.isEmpty)
        #expect(NotesPanelSession.saveDelay == .milliseconds(500))
        sleeper.release()
        await waitFor { !store.notes.isEmpty }
        #expect(store.notes.map(\.body) == ["abc"])
        #expect(session.lastEdited == opened)
        session.draft = "abcd"
        await waitFor { sleeper.pending == 1 }
        sleeper.release()
        await waitFor { store.notes.first?.body == "abcd" }
        #expect(store.notes.count == 1)
        await module.stop()
    }

    @Test func theTitleFollowsTheFirstLineLive() async throws {
        let session = NotesPanelSession(store: nil, isSynced: false, sleep: { _ in })
        #expect(session.title.isEmpty)
        #expect(NotesPanelText.header(title: session.title) == "NOTES · UNTITLED")
        session.draft = "# Staging DB\nhost"
        #expect(session.title == "Staging DB")
        #expect(NotesPanelText.header(title: session.title) == "NOTES · STAGING DB")
        session.draft = "\n  Wi-Fi\n"
        #expect(session.title == "Wi-Fi")
    }

    // MARK: Copy

    @Test func headerMetaAndFooterStrings() throws {
        #expect(String(localizedEnglish: NotesPanelText.meta(synced: true)) == "SYNCED · ENCRYPTED · ESC")
        #expect(String(localizedEnglish: NotesPanelText.meta(synced: false)) == "ENCRYPTED · ESC")
        var calendar = Calendar(identifier: .gregorian)
        let utc = try #require(TimeZone(identifier: "UTC"))
        calendar.timeZone = utc
        let date = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 11, day: 13, hour: 14, minute: 31)))
        #expect(NotesPanelText.edited(date, locale: Locale(identifier: "en_GB"), timeZone: utc) == "EDITED 14:31")
        for key in [
            "notes.panel.kicker", "notes.panel.separator", "notes.panel.header", "notes.panel.meta",
            "notes.panel.meta.synced", "notes.panel.edited", "notes.panel.editor", "notes.panel.newNote",
        ] {
            #expect(NotesText.string(key) != key, "missing catalog entry \(key)")
        }
    }

    @Test func syncedFollowsTheFolderUbiquity() async throws {
        let (module, _) = try await start(ubiquitous: true)
        module.togglePanel(focus: intent())
        #expect(module.panelSession?.isSynced == true)
        await module.stop()
        let (other, _) = try await start(ubiquitous: false)
        other.togglePanel(focus: intent())
        #expect(other.panelSession?.isSynced == false)
        await other.stop()
    }

    // MARK: States

    @Test func withoutAReadyKeyThePanelOpensOnTheTabState() async throws {
        let (module, context) = try await start(ready: false)
        #expect(module.tabContent == .setup)
        module.togglePanel(focus: intent())
        #expect(module.isPanelOpen)
        #expect(module.panelSession == nil)
        let panel = try #require(context.fakeHost.panel)
        _ = panel.content()  // NotesPanelView falls back to NotesTabView's setup card
        await module.stop()
    }

    @Test func aStoreThatCannotWriteIsReadOnly() async throws {
        try temp.create()
        let store = NoteStore(folder: temp.folder, key: key, io: NoteFileIO(deletion: .remove), watcher: nil)
        // Never loaded: `notLoaded` blocks writes.
        #expect(!store.canWrite)
        let session = NotesPanelSession(store: store, isSynced: false, sleep: { _ in })
        #expect(!session.canWrite)
        session.draft = "text"
        await session.save()
        await session.close()
        #expect(store.notes.isEmpty)
        #expect(session.noteID == nil)
    }

    // MARK: Privacy

    @Test func privacyDotsRenderAndTypingStillEdits() async throws {
        let session = NotesPanelSession(store: nil, isSynced: false, sleep: { _ in })
        session.draft = "Staging DB\n\npassword k7#Qe9"
        let masked = PrivacyLineMask.masked(session.draft)
        #expect(masked == "\(PrivacyMask.text)\n\n\(PrivacyMask.text)")
        #expect(!masked.contains("Staging"))
        let theme = try ThemeLoader.loadBundled().resolve(themeID: "chrome-hologram", look: .dark).theme
        let view = PrivacyLineDots(text: session.draft)
            .privacyActive(true)
            .vigieTheme(theme)
            .frame(width: 460, height: 120)
        let renderer = ImageRenderer(content: view)
        #expect(renderer.nsImage != nil)
        // The binding the editor writes to still edits the note while masked.
        session.draft += "\nmore"
        #expect(session.title == "Staging DB")
        #expect(session.draft.hasSuffix("more"))
    }
}
