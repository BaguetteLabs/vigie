import Foundation
import ModuleKit
import Testing

@testable import Notes

/// The Notes tab editor (Story 15.5 follow-up): edit mode, saving through the store, the list rows.
@MainActor @Suite struct NotesTabEditingTests {
    let temp = TempNotes()
    let key = SyncedKey.random()
    let sleeper = ManualSleeper()
    let secret = "k7#Qe9-hunter2"

    func makeStore(_ bodies: [String]) async throws -> (NoteStore, [Note]) {
        try temp.create()
        let ticks = Ticks()
        let store = NoteStore(
            folder: temp.folder, key: key, io: NoteFileIO(deletion: .remove), watcher: nil,
            now: { Date(timeIntervalSince1970: 1_800_000_000 + Double(ticks.next()) * 60) })
        await store.start()
        var created: [Note] = []
        for body in bodies { created.append(try await store.create(body: body)) }
        return (store, created)
    }

    func model(_ store: NoteStore) -> NotesTabModel {
        let sleeper = sleeper
        return NotesTabModel(store: store, isSynced: false, sleep: { try await sleeper.sleep($0) })
    }

    @Test func returnOpensTheEditorOnTheShownNoteAndEscapeLeavesIt() async throws {
        let (store, notes) = try await makeStore(["First\none", "Second\ntwo"])
        let model = model(store)
        let rows = model.rows(store.notes)
        #expect(!model.isEditing)
        #expect(model.press(.escape, rows: rows) == false)
        #expect(model.press(.enter, rows: rows))
        await model.settled()
        #expect(model.isEditing)
        // The newest note is the first row and the one shown.
        #expect(model.session?.noteID == notes[1].id)
        #expect(model.session?.draft == "Second\ntwo")
        // Return while editing is the editor's own (a new line), not the model's.
        #expect(model.press(.enter, rows: rows) == false)
        #expect(model.press(.escape, rows: rows))
        #expect(!model.isEditing)
        await model.settled()
    }

    @Test func editsSaveThroughTheStoreAndUpdateTheRow() async throws {
        let (store, notes) = try await makeStore(["Old title\nbody"])
        let model = model(store)
        await model.beginEditing(notes[0].id)
        let session = try #require(model.session)
        let before = try #require(store.note(notes[0].id)).modified
        session.draft = "New title\nbody ||\(secret)||"
        // Debounced: nothing is written until the wait passes.
        #expect(store.note(notes[0].id)?.body == "Old title\nbody")
        await Task.yield()
        while sleeper.pending == 0 { await Task.yield() }
        sleeper.release()
        for _ in 0..<500 where store.note(notes[0].id)?.body != session.draft {
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try #require(store.note(notes[0].id))
        #expect(saved.body == "New title\nbody ||\(secret)||")
        #expect(saved.modified > before)
        let rows = model.rows(store.notes)
        #expect(rows.count == 1)
        #expect(rows[0].title == "New title")
        #expect(rows[0].edited == saved.modified)
        #expect(rows[0].secretCount == 1)
        #expect(rows[0].summaryText == "body")
        for text in [rows[0].title, rows[0].summaryText, rows[0].summaryLine, "\(rows[0])"] {
            #expect(!text.contains(secret))
        }
        // The file on disk is encrypted: the secret is not in it as text.
        for name in try FileManager.default.contentsOfDirectory(atPath: temp.folder.path) {
            let data = try Data(contentsOf: temp.folder.appendingPathComponent(name))
            #expect(data.range(of: Data(secret.utf8)) == nil)
        }
    }

    @Test func leavingEditingSavesAtOnceAndKeepsABlankNote() async throws {
        let (store, notes) = try await makeStore(["Keep\nme"])
        let model = model(store)
        await model.beginEditing(notes[0].id)
        model.session?.draft = ""
        model.leaveEditing()
        #expect(!model.isEditing)
        await model.settled()
        // Saved without waiting for the debounce; the blank note stays in the list.
        #expect(store.note(notes[0].id)?.body == "")
        #expect(model.rows(store.notes).count == 1)
    }

    @Test func pickingAnotherNoteOrHidingTheEditedOneLeavesTheEditor() async throws {
        let (store, notes) = try await makeStore(["Alpha\na", "Beta\nb"])
        let model = model(store)
        await model.beginEditing(notes[0].id)
        model.session?.draft = "Alpha\nchanged"
        model.select(notes[1].id)
        #expect(!model.isEditing)
        await model.settled()
        #expect(store.note(notes[0].id)?.body == "Alpha\nchanged")
        await model.beginEditing(notes[1].id)
        model.query = "alpha"
        let rows = model.rows(store.notes)
        model.reconcile(shown: model.selected(in: rows))
        #expect(!model.isEditing)
        await model.settled()
    }

    @Test func aReadOnlyOrMissingNoteCannotBeEdited() async throws {
        let (store, _) = try await makeStore(["One"])
        let model = model(store)
        #expect(!model.canEdit(UUID()))
        await model.beginEditing(UUID())
        #expect(!model.isEditing)
    }

    // MARK: Keys

    @Test func arrowKeysMoveTheSelectionThroughTheResultsAndStopAtTheEnds() async throws {
        let (store, _) = try await makeStore(["Alpha one", "Beta two", "Alpha three"])
        let model = model(store)
        model.query = "alpha"
        let rows = model.rows(store.notes)
        #expect(rows.map(\.title) == ["Alpha three", "Alpha one"])
        #expect(model.selected(in: rows) == rows[0].id)
        #expect(model.press(.up, rows: rows))
        #expect(model.selected(in: rows) == rows[0].id)
        #expect(model.press(.down, rows: rows))
        #expect(model.selected(in: rows) == rows[1].id)
        #expect(model.press(.down, rows: rows))
        #expect(model.selected(in: rows) == rows[1].id)
        #expect(model.press(.up, rows: rows))
        #expect(model.selected(in: rows) == rows[0].id)
        // No results: the keys are not used.
        #expect(model.press(.down, rows: []) == false)
        #expect(model.press(.enter, rows: []) == false)
    }

    @Test func returnFromTheSearchFieldEditsTheSelectedResult() async throws {
        let (store, notes) = try await makeStore(["Alpha one", "Beta two"])
        let model = model(store)
        model.query = "alpha"
        let rows = model.rows(store.notes)
        #expect(model.press(.enter, rows: rows))
        await model.settled()
        #expect(model.session?.noteID == notes[0].id)
        // The arrows now belong to the editor.
        #expect(model.press(.down, rows: rows) == false)
        #expect(model.press(.up, rows: rows) == false)
    }

    @Test func escapeClearsTheSearchFirstThenLeaves() async throws {
        let (store, _) = try await makeStore(["Alpha one"])
        let model = model(store)
        model.query = "alp"
        let rows = model.rows(store.notes)
        #expect(model.press(.escape, rows: rows))
        #expect(model.query.isEmpty)
        // Nothing left to clear: the host gets the key and leaves.
        #expect(model.press(.escape, rows: model.rows(store.notes)) == false)
    }
}
