import Foundation
import Observation

/// The Notes tab's state (Story 15.5): the search text, the selected note, and the editor of the selected note.
///
/// - **Editing.** Return (or a click on the preview card, or `EDIT`) turns the preview into the panel's plain-text
///   editor: a ``NotesPanelSession`` opened on the selected note, so edits save through the note store with the
///   panel's debounce and encryption. Esc (or `DONE`) saves at once and returns to the preview. A note cleared of
///   text stays in the list (the panel deletes a blank note; the tab does not).
/// - **Selection.** The selection moves in the model; the list rows come from ``NotesList``.
@MainActor @Observable
public final class NotesTabModel {
    /// The search field text.
    public var query = ""
    /// The selected note; may name a note the search hides (``selected(in:)`` gives the one shown).
    public private(set) var selection: UUID?
    /// The editor of the selected note; nil while the card shows the preview.
    public private(set) var session: NotesPanelSession?

    @ObservationIgnored private weak var store: NoteStore?
    @ObservationIgnored private let isSynced: Bool
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var work: Task<Void, Never>?

    public init(
        store: NoteStore?, isSynced: Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.isSynced = isSynced
        self.sleep = sleep
    }

    public var isEditing: Bool { session != nil }

    /// True when the store can write, so the note can be edited.
    public func canEdit(_ id: UUID) -> Bool { store?.canWrite == true && store?.note(id) != nil }

    /// The rows of `notes` for the current search.
    public func rows(_ notes: [Note]) -> [NotesListRow] {
        NotesList.rows(notes, query: query)
    }

    /// The note the card shows: the selection when the rows hold it, else the first row.
    public func selected(in rows: [NotesListRow]) -> UUID? {
        NotesList.valid(selection, in: rows.map(\.id))
    }

    /// A click on a row. Leaves the editor first when another note is picked.
    public func select(_ id: UUID) {
        if let session, session.noteID != id { leaveEditing() }
        selection = id
    }

    /// Call when the shown note changes (a search that hides the edited note): the editor goes back to the preview.
    public func reconcile(shown: UUID?) {
        if let session, session.noteID != shown { leaveEditing() }
    }

    /// Opens the editor on `id` after any save in flight. Does nothing when the note is gone or the store cannot
    /// write.
    public func beginEditing(_ id: UUID) async {
        startEditing(id)
        await settled()
    }

    /// Back to the preview. The draft is saved first (in the background); the editor goes away now.
    public func leaveEditing() {
        guard let leaving = session else { return }
        session = nil
        let previous = work
        work = Task { @MainActor in
            await previous?.value
            await leaving.close(deletingBlank: false)
        }
    }

    /// Waits for the work in flight (a save after ``leaveEditing()``, an editor opening).
    public func settled() async {
        await work?.value
    }

    /// Starts editing `id` without blocking the caller (a key handler).
    public func startEditing(_ id: UUID) {
        let previous = work
        work = Task { @MainActor [weak self] in
            await previous?.value
            self?.open(id)
        }
    }

    private func open(_ id: UUID) {
        guard session == nil, let store, store.canWrite, let note = store.note(id) else { return }
        selection = id
        session = NotesPanelSession(store: store, isSynced: isSynced, opening: note, sleep: sleep)
    }

    /// Keys the tab reacts to besides typing.
    public enum Key: Hashable, Sendable {
        case up
        case down
        case enter
        case escape
    }

    /// A key press in the tab, from the list or from the search field. True when the model used it.
    ///
    /// - Up and Down move the selection through the rows (held at the ends); the editor keeps its own arrows.
    /// - Return opens the editor on the shown note; Esc in the editor returns to the preview.
    /// - Esc with the editor closed clears the search text first; with no search text it is not used, so the host
    ///   leaves.
    public func press(_ key: Key, rows: [NotesListRow]) -> Bool {
        switch key {
        case .up, .down:
            guard !isEditing, !rows.isEmpty else { return false }
            selection = NotesList.move(selected(in: rows), by: key == .up ? -1 : 1, in: rows.map(\.id))
            return true
        case .enter:
            guard !isEditing, let id = selected(in: rows) else { return false }
            startEditing(id)
            return true
        case .escape:
            if isEditing {
                leaveEditing()
                return true
            }
            guard !query.isEmpty else { return false }
            query = ""
            return true
        }
    }
}

extension NotesModule {
    /// The state of one Notes tab (search, selection, editor).
    func makeTabModel() -> NotesTabModel {
        NotesTabModel(store: store, isSynced: folder.map(isUbiquitous) ?? false, sleep: panelSleep)
    }
}
