import Foundation
import Observation

/// One opening of the floating notes panel (Story 15.3): the note being written and its autosave.
///
/// - **Which note.** The most recently edited note (by modification time) opens again, so the panel picks up where
///   the user left off; a new, empty note starts only when there are no notes, or through ``startNewNote()``.
/// - **An empty note is never written.** The note file is created on the first save whose body has text; a blank
///   draft never creates one. A note that is blank when the panel closes (an empty note found at open, or one the
///   user cleared) is deleted (Trash).
/// - **Autosave.** Each edit restarts a ``saveDelay`` (500 ms) debounce; Esc and close save at once. Saves run one
///   after the other, so a create is never doubled.
/// - Nothing is written while the store cannot write (`canWrite == false`): the panel is then read-only.
@MainActor @Observable
public final class NotesPanelSession {
    /// The autosave debounce.
    public nonisolated static let saveDelay: Duration = .milliseconds(500)

    /// The note written so far; nil until the first save with text (or the note reopened at open).
    public private(set) var noteID: UUID?
    /// The editor text (Markdown source). Each change schedules a save.
    public var draft: String {
        didSet {
            guard draft != oldValue else { return }
            refreshSecrets()
            guard !isClosed else { return }
            scheduleSave()
        }
    }
    /// The secrets of the draft (Story 15.4).
    public private(set) var secretDocument = NoteSecretDocument(body: "")
    /// Which secrets are revealed.
    public let reveals = SecretRevealState()
    /// When the note was last written (the footer's `EDITED HH:MM`); nil before the first save of a new note.
    public private(set) var lastEdited: Date?
    /// True when the notes folder is in iCloud Drive (checked once, when the panel opens): the header then reads
    /// `SYNCED · ENCRYPTED · ESC`.
    public let isSynced: Bool
    public private(set) var isClosed = false
    /// How many times the editor was asked to take keyboard focus. The panel is opened deliberately (the shortcut),
    /// so the editor is asked once at open (1); the view focuses the text field when this value is new to it.
    public private(set) var focusRequests = 1
    /// True when an existing note was reopened at open.
    public let reusedNote: Bool

    @ObservationIgnored private weak var store: NoteStore?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var lastSave: Task<Void, Never>?

    /// - Parameters:
    ///   - store: the module's store (nil: nothing is written).
    ///   - opening: the note to edit (the Notes tab editor, Story 15.5 follow-up); nil picks the panel's note.
    ///   - sleep: the debounce wait (tests drive it).
    public init(
        store: NoteStore?, isSynced: Bool, opening: Note? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.isSynced = isSynced
        self.sleep = sleep
        if let store, let note = opening ?? Self.noteToOpen(in: store.notes) {
            noteID = note.id
            draft = note.body
            lastEdited = note.modified
            reusedNote = true
        } else {
            draft = ""
            reusedNote = false
        }
        refreshSecrets()
    }

    private func refreshSecrets() {
        secretDocument = NoteSecretDocument(body: draft)
        reveals.update(secrets: secretDocument.secrets)
    }

    /// The title derived live from the draft (first non-empty line); empty for a blank draft.
    public var title: String { Note.title(of: draft) }

    /// False while the store refuses writes (or there is none): the editor is read-only.
    public var canWrite: Bool { store?.canWrite ?? false }

    /// The note the panel opens on: the most recently edited one (by modification time; the creation time breaks
    /// a tie); nil when there are no notes, which means a new note.
    static func noteToOpen(in notes: [Note]) -> Note? {
        notes.max { ($0.modified, $0.created) < ($1.modified, $1.created) }
    }

    static func isBlank(_ body: String) -> Bool {
        body.allSatisfy(\.isWhitespace)
    }

    // MARK: Saving

    private func scheduleSave() {
        debounce?.cancel()
        let sleep = sleep
        debounce = Task { @MainActor [weak self] in
            do {
                try await sleep(Self.saveDelay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    /// Saves now (Esc), after any save already running.
    public func save() async {
        debounce?.cancel()
        debounce = nil
        let previous = lastSave
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.write()
        }
        lastSave = task
        await task.value
    }

    /// Asks the editor to take keyboard focus again.
    public func requestFocus() {
        focusRequests += 1
    }

    /// False while the draft is blank (it is already a new note) or the store cannot write.
    public var canStartNewNote: Bool { canWrite && !Self.isBlank(draft) }

    /// The explicit new-note action: saves the note being written, then starts an empty one.
    public func startNewNote() async {
        guard canStartNewNote else { return }
        await save()
        noteID = nil
        lastEdited = nil
        draft = ""
        debounce?.cancel()
        debounce = nil
        requestFocus()
    }

    /// The panel closed: saves the draft, then deletes the note if it is blank (`deletingBlank`; the Notes tab
    /// editor keeps it). Later edits are ignored.
    public func close(deletingBlank: Bool = true) async {
        isClosed = true
        await save()
        guard deletingBlank, let noteID, Self.isBlank(draft), let store, store.canWrite, store.note(noteID) != nil
        else { return }
        try? await store.delete(noteID)
        self.noteID = nil
    }

    private func write() async {
        guard let store, store.canWrite else { return }
        let body = draft
        if let noteID {
            // Deleted elsewhere meanwhile: nothing to update.
            guard store.note(noteID) != nil else { return }
            if let note = try? await store.update(noteID, body: body), note.body == body {
                lastEdited = note.modified
            }
        } else {
            guard !Self.isBlank(body) else { return }
            if let note = try? await store.create(body: body) {
                noteID = note.id
                lastEdited = note.modified
            }
        }
    }
}
