import ModuleKit
import SwiftUI
import VigieUI

/// The secrets of a note (Story 15.4, DESIGN "Secret mask", mockup `key-notes.html`): each inline `||…||` as a
/// fixed-width dots chip with `COPY`, each ```` ```secret ```` block as a `SECRET · N LINES` card with `REVEAL` and
/// `COPY`. Click reveals or hides (never while Privacy mode is on); `COPY` copies without revealing.
struct NoteSecretsView: View {
    @Environment(\.vigieTheme) private var theme
    let secrets: [NoteSecret]
    let reveals: SecretRevealState
    let copied: SecretCopy?
    let copy: (NoteSecret) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing(.actionGap)) {
            ForEach(secrets) { secret in
                switch secret.kind {
                case .inline:
                    SecretInlineRow(secret: secret, reveals: reveals, copied: copied, copy: copy)
                case .block:
                    SecretBlockCard(secret: secret, reveals: reveals, copied: copied, copy: copy)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The accent of a copied secret: gold in the Tactical look, `iris-1` otherwise (DESIGN).
@MainActor func secretCopiedRole(_ theme: Theme) -> ColorRole { theme.usesCornerMarks ? .gold : .iris1 }

/// A small caps action (`REVEAL`, `HIDE`, `COPY`, `COPIED`).
struct SecretAction: View {
    @Environment(\.vigieTheme) private var theme
    let title: LocalizedStringResource
    var emphasized = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(theme.font(.kicker))
                .tracking(theme.tracking(.kicker))
                .textCase(.uppercase)
                .foregroundStyle(theme.color(emphasized ? secretCopiedRole(theme) : .ink2))
                .lineLimit(1)
        }
        .buttonStyle(.plain)
    }
}

/// An inline secret as it sits in the text: the masked chip (click reveals or hides) and its `COPY`.
struct SecretInlineChip: View {
    @Environment(\.vigieTheme) private var theme
    @Environment(\.privacyActive) private var privacyActive
    let secret: NoteSecret
    let reveals: SecretRevealState
    let copied: SecretCopy?
    let copy: (NoteSecret) -> Void

    var body: some View {
        let revealed = reveals.isRevealed(secret, privacyActive: privacyActive)
        let isCopied = copied?.isCopy(of: secret) == true
        HStack(spacing: theme.spacing(.glyphGap)) {
            Button {
                reveals.toggle(secret, privacyActive: privacyActive)
            } label: {
                Text(verbatim: revealed ? secret.value : SecretMask.inline)
                    .font(theme.font(.code))
                    .foregroundStyle(theme.color(revealed ? .iris3 : .ink2))
                    .lineLimit(1)
                    .padding(.horizontal, SecretMetrics.chipPaddingX)
                    .padding(.vertical, SecretMetrics.chipPaddingY)
                    .background(
                        theme.color(revealed ? .iris3 : .ink1).opacity(revealed ? 0.07 : 0.06),
                        in: RoundedRectangle(cornerRadius: theme.radius(.code), style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: theme.radius(.code), style: .continuous)
                            .strokeBorder(
                                isCopied
                                    ? theme.color(secretCopiedRole(theme)).opacity(0.45)
                                    : theme.borderColor(revealed ? .iris3 : .ink1, opacity: revealed ? 0.3 : 0.14),
                                lineWidth: theme.a11y.hairlineWidth)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                Text(NotesText.resource(revealed ? "notes.secret.a11y.revealed" : "notes.secret.a11y.hidden")))
            SecretAction(
                title: NotesText.resource(isCopied ? "notes.secret.copied" : "notes.secret.copy"), emphasized: isCopied
            ) { copy(secret) }
        }
        .fixedSize()
        .onChange(of: privacyActive) { reveals.privacyChanged(active: privacyActive) }
    }
}

/// An inline secret on a row of its own (the panel's secrets list): the label before it, then the chip.
struct SecretInlineRow: View {
    @Environment(\.vigieTheme) private var theme
    let secret: NoteSecret
    let reveals: SecretRevealState
    let copied: SecretCopy?
    let copy: (NoteSecret) -> Void

    var body: some View {
        HStack(spacing: theme.spacing(.glyphGap)) {
            if !secret.leadingText.isEmpty {
                Text(verbatim: secret.leadingText)
                    .font(theme.font(.prose))
                    .foregroundStyle(theme.color(.ink2))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .sensitive()
            }
            SecretInlineChip(secret: secret, reveals: reveals, copied: copied, copy: copy)
            Spacer(minLength: 0)
        }
    }
}

struct SecretBlockCard: View {
    @Environment(\.vigieTheme) private var theme
    @Environment(\.privacyActive) private var privacyActive
    let secret: NoteSecret
    let reveals: SecretRevealState
    let copied: SecretCopy?
    let copy: (NoteSecret) -> Void

    var body: some View {
        let revealed = reveals.isRevealed(secret, privacyActive: privacyActive)
        let isCopied = copied?.isCopy(of: secret) == true
        VStack(alignment: .leading, spacing: theme.spacing(.actionGap)) {
            HStack(spacing: theme.spacing(.glyphGap)) {
                Text(NotesText.secretBlockHeader(secret.lineCount))
                    .font(theme.font(.kicker))
                    .tracking(theme.tracking(.kicker))
                    .textCase(.uppercase)
                    .foregroundStyle(theme.color(.ink3))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if PrivacyReveal.isAvailable(privacyActive: privacyActive) {
                    SecretAction(title: NotesText.resource(revealed ? "notes.secret.hide" : "notes.secret.reveal")) {
                        reveals.toggle(secret, privacyActive: privacyActive)
                    }
                }
                SecretAction(
                    title: NotesText.resource(isCopied ? "notes.secret.copied" : "notes.secret.copy"),
                    emphasized: isCopied
                ) { copy(secret) }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines(revealed: revealed).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(theme.font(.code))
                        .foregroundStyle(theme.color(revealed ? .iris3 : .ink3))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, theme.spacing(.cardPaddingX))
        .padding(.vertical, theme.spacing(.cardPaddingY))
        .background(
            theme.color(.ink1).opacity(0.03),
            in: RoundedRectangle(cornerRadius: theme.radius(.card), style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: theme.radius(.card), style: .continuous)
                .strokeBorder(
                    isCopied
                        ? theme.color(secretCopiedRole(theme)).opacity(0.45)
                        : theme.borderColor(.ink1, opacity: 0.10),
                    lineWidth: theme.a11y.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .onChange(of: privacyActive) { reveals.privacyChanged(active: privacyActive) }
    }

    private func lines(revealed: Bool) -> [String] {
        if revealed { return secret.value.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) }
        return Array(repeating: SecretMask.blockLine, count: max(1, secret.lineCount))
    }
}

/// The panel footer's left slot after a copy: `COPIED · CLEARS IN 30S` over a 1px line draining across the
/// clipboard clear delay.
struct SecretCopyFooter: View {
    @Environment(\.vigieTheme) private var theme
    let copy: SecretCopy

    var body: some View {
        TimelineView(.periodic(from: copy.startedAt, by: SecretMetrics.tick)) { timeline in
            let seconds = Int(copy.remaining(at: timeline.date).rounded(.up))
            Text(NotesText.copiedClears(seconds: seconds))
                .font(theme.font(.kicker))
                .tracking(theme.tracking(.kicker))
                .textCase(.uppercase)
                .foregroundStyle(theme.color(secretCopiedRole(theme)))
                .lineLimit(1)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

/// The 1px draining line at the footer's top edge.
struct SecretDrainLine: View {
    @Environment(\.vigieTheme) private var theme
    let copy: SecretCopy

    var body: some View {
        TimelineView(.periodic(from: copy.startedAt, by: SecretMetrics.tick)) { timeline in
            GeometryReader { proxy in
                Rectangle()
                    .fill(theme.color(secretCopiedRole(theme)))
                    .frame(width: proxy.size.width * copy.fraction(at: timeline.date), height: theme.a11y.hairlineWidth)
            }
            .frame(height: theme.a11y.hairlineWidth)
        }
        .accessibilityHidden(true)
    }
}

/// The fixed-width masks: the same dots whatever the secret's length (DESIGN "Secret mask").
enum SecretMask {
    static let inline = String(repeating: "\u{2022}", count: 10)
    static let blockLine = String(repeating: "\u{2022}", count: 36)
}

enum SecretMetrics {
    static let chipPaddingX: CGFloat = 7
    static let chipPaddingY: CGFloat = 1
    /// Redraw step of the countdown and the draining line, in seconds.
    static let tick: TimeInterval = 0.25
    /// The panel's secrets area is at most this tall; it scrolls beyond.
    static let panelMaxHeight: CGFloat = 132
}
