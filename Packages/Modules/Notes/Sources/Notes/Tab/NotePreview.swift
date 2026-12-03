import Foundation

/// A note body laid out for the Notes tab preview (Story 15.5): Markdown lines with every secret as a piece or a
/// block of its own, so the view never draws a secret value unless the user reveals it. Each secret appears once,
/// in place: the view draws no separate secrets list.
public enum NotePreviewBlock: Hashable, Sendable {
    /// A piece of a line.
    public enum Piece: Hashable, Sendable {
        /// Inline Markdown source.
        case text(String)
        /// An inline `||…||` secret, drawn as a fixed-width mask.
        case secret(NoteSecret)
    }

    /// A line. `heading` is the `#` level (0 for plain text); `isCode` marks a line inside a code fence.
    case line([Piece], heading: Int, isCode: Bool)
    case blank
    /// A ```` ```secret ```` block, drawn as a card.
    case secretBlock(NoteSecret)

    /// The blocks of `body`: blank runs collapsed, none at either end.
    public static func blocks(of body: String) -> [NotePreviewBlock] {
        var builder = Builder()
        for segment in NoteSecretDocument(body: body).segments {
            switch segment {
            case .text(let text): builder.add(text)
            case .secret(let secret): builder.add(secret)
            }
        }
        return builder.finish()
    }

    /// How many secrets `blocks` draws, each one once: inline pieces and secret blocks.
    public static func secretCount(in blocks: [NotePreviewBlock]) -> Int {
        blocks.reduce(0) { total, block in
            switch block {
            case .blank: total
            case .secretBlock: total + 1
            case .line(let pieces, _, _): total + pieces.filter { if case .secret = $0 { true } else { false } }.count
            }
        }
    }

    private struct Builder {
        var blocks: [NotePreviewBlock] = []
        var pieces: [Piece] = []
        var inCode = false
        /// The newline that ends a secret block's closing fence belongs to the block.
        var skipNewline = false

        mutating func add(_ text: String) {
            var text = Substring(text)
            if skipNewline {
                skipNewline = false
                if text.hasPrefix("\n") { text = text.dropFirst() }
            }
            let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
            for (index, part) in parts.enumerated() {
                if index > 0 { flush() }
                if !part.isEmpty { pieces.append(.text(String(part))) }
            }
        }

        mutating func add(_ secret: NoteSecret) {
            switch secret.kind {
            case .inline:
                pieces.append(.secret(secret))
            case .block:
                if !pieces.isEmpty { flush() }
                blocks.append(.secretBlock(secret))
                skipNewline = true
            }
        }

        mutating func flush() {
            defer { pieces = [] }
            if pieces.isEmpty {
                blocks.append(.blank)
                return
            }
            if case .text(let first) = pieces[0], pieces.count == 1,
                first.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            {
                inCode.toggle()
                return
            }
            if !inCode, case .text(let first) = pieces[0] {
                let level = first.prefix { $0 == "#" }.count
                let rest = first.dropFirst(level)
                if (1...6).contains(level), rest.first == " " {
                    pieces[0] = .text(String(rest.dropFirst()))
                    blocks.append(.line(pieces, heading: level, isCode: false))
                    return
                }
            }
            blocks.append(.line(pieces, heading: 0, isCode: inCode))
        }

        mutating func finish() -> [NotePreviewBlock] {
            if !pieces.isEmpty { flush() }
            var result: [NotePreviewBlock] = []
            for block in blocks {
                if block == .blank, result.last == .blank || result.isEmpty { continue }
                result.append(block)
            }
            while result.last == .blank { result.removeLast() }
            return result
        }
    }
}
