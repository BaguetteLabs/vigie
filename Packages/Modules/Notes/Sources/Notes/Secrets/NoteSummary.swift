import Foundation

/// The one-line summary of a note for lists (Story 15.4): its text without the title line, secrets removed, and
/// `N SECRETS` when it holds any. Secret text never appears (FR75).
public enum NoteSummary {
    /// Longest summary text kept, in characters.
    public static let maxLength = 120

    public static func secretCount(in body: String) -> Int {
        NoteSecretDocument(body: body).count
    }

    /// The text part: the first non-empty lines after the title with every secret removed, on one line.
    public static func text(of body: String) -> String {
        let visible = NoteSecretDocument(body: body).textWithoutSecrets
        var lines = visible.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        lines.removeAll { $0.isEmpty }
        if !lines.isEmpty { lines.removeFirst() }
        return String(lines.joined(separator: " ").prefix(maxLength))
    }

    /// `<text> · N SECRETS`, or just one of the two.
    public static func line(of body: String) -> String {
        let text = text(of: body)
        let count = secretCount(in: body)
        guard count > 0 else { return text }
        let label = String(localized: NotesText.secretCount(count))
        return text.isEmpty ? label : NotesText.format("notes.secret.summary", text, label)
    }
}
