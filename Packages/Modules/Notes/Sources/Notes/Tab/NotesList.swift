import Foundation

/// One line of the Notes tab list (Story 15.5): title, last edit and the summary, with secrets removed from
/// every part (FR75). The title and the summary text are the parts Privacy mode hides; the edit time and the
/// secret count stay (UX-DR98).
public struct NotesListRow: Identifiable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public let id: UUID
    /// The first non-empty line without secrets; empty when the note has no text.
    public let title: String
    public let edited: Date
    /// The summary text without secrets (``NoteSummary/text(of:)``).
    public let summaryText: String
    public let secretCount: Int
    /// The summary as ``NoteSummary/line(of:)`` gives it: text and `N SECRETS`.
    public let summaryLine: String
    /// Non-secret text the search reads (title and body without secrets).
    let searchable: String

    public init(_ note: Note) {
        let document = NoteSecretDocument(body: note.body)
        let visible = document.textWithoutSecrets
        let title = NotesList.displayTitle(of: note)
        id = note.id
        self.title = title
        edited = note.modified
        summaryText = NoteSummary.text(of: note.body)
        secretCount = document.count
        summaryLine = NoteSummary.line(of: note.body)
        searchable = title + "\n" + visible
    }

    public var description: String { "NotesListRow(\(id.uuidString.lowercased()))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "secretCount": secretCount]) }
}

/// The pure rules of the Notes tab list: order, search, selection and the edit-time label.
public enum NotesList {
    /// The rows of `notes`, most recently edited first, that match `query` (title and non-secret text, ignoring
    /// case and accents; every word must match). An empty query keeps all.
    public static func rows(_ notes: [Note], query: String) -> [NotesListRow] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return notes.sorted { ($0.modified, $0.id.uuidString) > ($1.modified, $1.id.uuidString) }
            .map(NotesListRow.init)
            .filter { row in
                words.allSatisfy {
                    row.searchable.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }
            }
    }

    /// The title of `note` for display: from its text without secrets (a first line that is a secret never
    /// shows), keeping a conflict copy's suffix.
    public static func displayTitle(of note: Note) -> String {
        let title = Note.title(of: NoteSecretDocument(body: note.body).textWithoutSecrets)
        let isConflict = note.title == NoteStore.conflictTitle(Note.title(of: note.body))
        return isConflict ? NoteStore.conflictTitle(title) : title
    }

    /// `selection` when it is one of `ids`, else the first id.
    public static func valid(_ selection: UUID?, in ids: [UUID]) -> UUID? {
        if let selection, ids.contains(selection) { return selection }
        return ids.first
    }

    /// The selection moved by `offset` rows, held at the ends.
    public static func move(_ selection: UUID?, by offset: Int, in ids: [UUID]) -> UUID? {
        guard !ids.isEmpty else { return nil }
        guard let current = valid(selection, in: ids), let index = ids.firstIndex(of: current) else { return ids.first }
        return ids[min(ids.count - 1, max(0, index + offset))]
    }

    /// The last edit as the list shows it: the time today, the weekday within the last week, else day and month.
    public static func editedLabel(
        _ date: Date, now: Date, calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) {
            style = style.hour().minute()
        } else if let days = calendar.dateComponents([.day], from: date, to: now).day, days >= 0, days < 7 {
            style = style.weekday(.abbreviated)
        } else {
            style = style.day().month(.abbreviated)
        }
        return date.formatted(style)
    }
}
