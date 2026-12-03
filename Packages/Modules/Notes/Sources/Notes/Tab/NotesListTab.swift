import ModuleKit
import SwiftUI
import VigieUI

/// The ready Notes tab (Story 15.5, DESIGN "Notes tab", mockup `key-notes.html`): a list on the left (search
/// field and note count on top; title, last edit and a summary line per note) and the selected note's preview on
/// the right with every secret masked. `↑↓` move the selection when the tab has focus. Privacy mode (AD-24) turns
/// titles, summary text and the preview into fixed-width dots; the count, the edit times and `N SECRETS` stay.
struct NotesListTab: View {
    @Environment(\.vigieTheme) private var theme
    let module: NotesModule
    let notes: [Note]
    @State private var model: NotesTabModel

    init(module: NotesModule, notes: [Note]) {
        self.module = module
        self.notes = notes
        _model = State(initialValue: module.makeTabModel())
    }

    var body: some View {
        let rows = model.rows(notes)
        let selected = model.selected(in: rows)
        HStack(alignment: .top, spacing: theme.spacing(.gridGap)) {
            VStack(spacing: theme.spacing(.rowGap)) {
                NotesSearchField(
                    query: $model.query, count: notes.count, press: { model.press($0, rows: rows) })
                if rows.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    ScrollFadeList(showsHint: false) {
                        VStack(spacing: NotesTabMetrics.rowSpacing) {
                            ForEach(rows) { row in
                                NotesListRowView(row: row, isSelected: row.id == selected) { model.select(row.id) }
                            }
                        }
                    }
                }
            }
            .frame(width: theme.componentLength("notes-list", "width"))
            .frame(maxHeight: .infinity, alignment: .top)
            if let selected, let note = notes.first(where: { $0.id == selected }) {
                NotePreviewCard(module: module, note: note, model: model, rows: rows)
            } else {
                WidgetCard {
                    EmptyStateBlock(VigieCopy.noMatch)
                }
            }
        }
        .padding(.horizontal, theme.spacing(.gridPaddingX))
        .padding(.top, theme.spacing(.cardPaddingY))
        .padding(.bottom, theme.spacing(.gridPaddingX))
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .return, .escape]) { press in
            guard press.modifiers.isEmpty, let key = NotesTabModel.Key(press.key) else { return .ignored }
            return model.press(key, rows: rows) ? .handled : .ignored
        }
        .onChange(of: selected) { model.reconcile(shown: selected) }
        .onDisappear { model.leaveEditing() }
    }
}

/// The search pill: the field on the left, the note count on the right (`6 NOTES`).
struct NotesSearchField: View {
    @Environment(\.vigieTheme) private var theme
    @Binding var query: String
    let count: Int
    /// Sends a key to the tab model; true when it used the key.
    let press: (NotesTabModel.Key) -> Bool

    var body: some View {
        HStack(spacing: theme.spacing(.glyphGap)) {
            TextField(text: $query) { Text(NotesText.resource("notes.search.placeholder")) }
                .textFieldStyle(.plain)
                .font(theme.font(.body))
                .foregroundStyle(theme.color(.ink1))
                .accessibilityLabel(Text(NotesText.resource("notes.search.placeholder")))
                // The field keeps keyboard focus while the user types, so the arrows, Return and Esc are taken
                // here: a parent's key handler does not see them while a text field has focus.
                .onKeyPress(keys: [.upArrow, .downArrow, .escape]) { keyPress in
                    guard keyPress.modifiers.isEmpty, let key = NotesTabModel.Key(keyPress.key) else { return .ignored }
                    return press(key) ? .handled : .ignored
                }
                .onSubmit { _ = press(.enter) }
            Text(NotesText.noteCount(count))
                .font(theme.font(.kicker))
                .tracking(theme.tracking(.kicker))
                .textCase(.uppercase)
                .foregroundStyle(theme.color(.ink3))
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, theme.spacing(.cardPaddingX))
        .frame(height: NotesTabMetrics.searchHeight)
        .background(theme.color(.ink1).opacity(NotesTabMetrics.searchTint), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                theme.borderColor(.ink1, opacity: NotesTabMetrics.searchBorder), lineWidth: theme.a11y.hairlineWidth)
        }
    }
}

/// One note of the list: title and edit time on the first line, the summary under them.
struct NotesListRowView: View {
    @Environment(\.vigieTheme) private var theme
    @Environment(\.locale) private var locale
    let row: NotesListRow
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: NotesTabMetrics.lineGap) {
                HStack(spacing: theme.spacing(.glyphGap)) {
                    title
                        .font(theme.font(.body))
                        .foregroundStyle(theme.color(.ink1))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: NotesList.editedLabel(row.edited, now: Date(), locale: locale))
                        .font(theme.font(.kicker))
                        .tracking(theme.tracking(.kicker))
                        .textCase(.uppercase)
                        .foregroundStyle(theme.color(.ink3))
                        .lineLimit(1)
                        .fixedSize()
                }
                summary
                    .font(theme.font(.code))
                    .foregroundStyle(theme.color(.ink3))
                    .lineLimit(1)
            }
            .padding(.horizontal, theme.spacing(.cardPaddingX))
            .padding(.vertical, theme.spacing(.actionGap))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: theme.radius(.row), style: .continuous)
                        .fill(theme.color(.ink1).opacity(NotesTabMetrics.selectedTint))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowHoverBrighten()
        .keyboardSelectionRing(isSelected: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder private var title: some View {
        if row.title.isEmpty {
            Text(NotesText.resource("notes.untitled")).sensitive()
        } else {
            Text(verbatim: row.title).sensitive()
        }
    }

    /// The summary text (hidden by Privacy mode) and the secret count (kept): `<text> · N SECRETS`.
    @ViewBuilder private var summary: some View {
        HStack(spacing: 0) {
            if !row.summaryText.isEmpty {
                Text(verbatim: row.summaryText).sensitive()
            }
            if row.secretCount > 0 {
                if !row.summaryText.isEmpty { Text(verbatim: NotesTabMetrics.separator) }
                Text(NotesText.secretCount(row.secretCount)).textCase(.uppercase)
            }
        }
    }
}

/// The selected note on the right: a card with its title and `EDITED 14:31` and the text. Each secret shows once,
/// in place: an inline one as a masked chip with `COPY` at its place in the text, a block as a card.
struct NotePreviewCard: View {
    @Environment(\.vigieTheme) private var theme
    @Environment(\.locale) private var locale
    let module: NotesModule
    let note: Note
    let model: NotesTabModel
    let rows: [NotesListRow]
    @State private var reveals = SecretRevealState()

    var body: some View {
        let title = NotesList.displayTitle(of: note)
        WidgetCard {
            VStack(alignment: .leading, spacing: theme.spacing(.rowGap)) {
                HStack(spacing: theme.spacing(.glyphGap)) {
                    Group {
                        if title.isEmpty {
                            Text(NotesText.resource("notes.untitled")).sensitive()
                        } else {
                            Text(verbatim: title).sensitive()
                        }
                    }
                    .font(theme.font(.cardTitle))
                    .tracking(theme.tracking(.cardTitle))
                    .textCase(.uppercase)
                    .foregroundStyle(theme.color(.ink2))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if model.canEdit(note.id) {
                        SecretAction(title: NotesText.resource(editing ? "notes.tab.done" : "notes.tab.edit")) {
                            if editing {
                                model.leaveEditing()
                            } else {
                                model.startEditing(note.id)
                            }
                        }
                    }
                    Text(verbatim: NotesPanelText.edited(note.modified, locale: locale))
                        .font(theme.font(.kicker))
                        .tracking(theme.tracking(.kicker))
                        .textCase(.uppercase)
                        .foregroundStyle(theme.color(.ink3))
                        .lineLimit(1)
                }
                if let session = model.session, editing {
                    NotesPanelEditor(session: session, module: module, inset: false)
                        .onKeyPress(.escape) { model.press(.escape, rows: rows) ? .handled : .ignored }
                        .onExitCommand { _ = model.press(.escape, rows: rows) }
                } else {
                    preview
                }
                if let copy = module.secretCopy {
                    NotesTabCopyFooter(copy: copy)
                }
            }
        }
        .id(note.id)
        .onAppear { reveals.update(secrets: NoteSecretDocument(body: note.body).secrets) }
        .onChange(of: note.body) { reveals.update(secrets: NoteSecretDocument(body: note.body).secrets) }
    }

    private var editing: Bool { model.session?.noteID == note.id }

    /// The rendered note; a click outside the secret chips and cards opens the editor.
    private var preview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.spacing(.actionGap)) {
                ForEach(Array(NotePreviewBlock.blocks(of: note.body).enumerated()), id: \.offset) { _, block in
                    NotePreviewBlockView(block: block, reveals: reveals, module: module)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { if model.canEdit(note.id) { model.startEditing(note.id) } }
        }
        .scrollIndicators(.never)
    }
}

/// After a secret copy: `COPIED · CLEARS IN 30S` under the preview, over a 1px line that drains across the
/// clipboard clear delay (Story 15.4). Same views and `SecretCopy` state as the panel footer.
struct NotesTabCopyFooter: View {
    @Environment(\.vigieTheme) private var theme
    let copy: SecretCopy

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing(.glyphGap)) {
            SecretDrainLine(copy: copy)
            SecretCopyFooter(copy: copy)
        }
    }
}

struct NotePreviewBlockView: View {
    @Environment(\.vigieTheme) private var theme
    let block: NotePreviewBlock
    let reveals: SecretRevealState
    let module: NotesModule

    var body: some View {
        switch block {
        case .blank:
            Color.clear.frame(height: theme.spacing(.rowGap))
        case .secretBlock(let secret):
            SecretBlockCard(
                secret: secret, reveals: reveals, copied: module.secretCopy, copy: { module.copySecret($0) })
        case .line(let pieces, let heading, let isCode):
            NotePreviewLine(
                pieces: pieces, heading: heading, isCode: isCode, reveals: reveals, copied: module.secretCopy,
                copy: { module.copySecret($0) })
        }
    }
}

/// A text line of the preview: Markdown inline styling; each inline secret is a masked chip with `COPY` at its
/// place in the line. Under Privacy mode the text turns into one dots mask; the chips stay (they are masked, and
/// `COPY` still works).
struct NotePreviewLine: View {
    @Environment(\.vigieTheme) private var theme
    let pieces: [NotePreviewBlock.Piece]
    let heading: Int
    let isCode: Bool
    let reveals: SecretRevealState
    let copied: SecretCopy?
    let copy: (NoteSecret) -> Void

    var body: some View {
        if hasSecret {
            InlineFlowLayout(rowSpacing: theme.spacing(.glyphGap)) {
                ForEach(Array(pieces.enumerated()), id: \.offset) { _, piece in
                    switch piece {
                    case .text(let source):
                        styled(Text(NotePreviewLine.attributed(source)))
                            .fixedSize(horizontal: false, vertical: true)
                            .sensitive()
                    case .secret(let secret):
                        SecretInlineChip(secret: secret, reveals: reveals, copied: copied, copy: copy)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            styled(Text(NotePreviewLine.joined(pieces)))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .sensitive()
        }
    }

    private var hasSecret: Bool {
        pieces.contains { if case .secret = $0 { true } else { false } }
    }

    private func styled(_ text: Text) -> some View {
        text
            .font(theme.font(isCode ? .code : .prose))
            .foregroundStyle(theme.color(heading > 0 ? .ink1 : .ink2))
            .fontWeight(heading > 0 ? .semibold : nil)
    }

    /// The text pieces of a line without secrets, as one attributed string.
    static func joined(_ pieces: [NotePreviewBlock.Piece]) -> AttributedString {
        pieces.reduce(into: AttributedString()) { result, piece in
            if case .text(let source) = piece { result += attributed(source) }
        }
    }

    static func attributed(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
    }
}

extension NotesTabModel.Key {
    /// The model key for a SwiftUI key, nil for keys the tab does not use.
    init?(_ key: KeyEquivalent) {
        switch key {
        case .upArrow: self = .up
        case .downArrow: self = .down
        case .return: self = .enter
        case .escape: self = .escape
        default: return nil
        }
    }
}

enum NotesTabMetrics {
    static let searchHeight: CGFloat = 26
    static let rowSpacing: CGFloat = 2
    static let lineGap: CGFloat = 5
    static let searchTint = 0.035
    static let searchBorder = 0.07
    static let selectedTint = 0.07
    static let separator = " \u{00B7} "
}
