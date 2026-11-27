import Foundation
import Markdown

/// One secret found in a note (Story 15.4): an inline `||…||` or a fenced ```` ```secret ```` block.
///
/// The value lives in memory only. `description`, `debugDescription` and the mirror never show it, so a stray
/// `print` or log interpolation cannot leak it.
public struct NoteSecret: Identifiable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public enum Kind: Hashable, Sendable {
        case inline
        case block
    }

    /// Position among the note's secrets, in source order.
    public let id: Int
    public let kind: Kind
    /// The plain value: the text between the bars, or the block's lines.
    let value: String
    /// Lines of a block (0 for an empty block); 1 for an inline secret.
    public let lineCount: Int
    /// The non-secret text before an inline secret on its line (a label such as `password`), trimmed and cut.
    let leadingText: String
    /// Identifies this value for "was this the secret I copied" (process-local, never persisted).
    let fingerprint: Int

    init(id: Int, kind: Kind, value: String, leadingText: String = "") {
        self.id = id
        self.kind = kind
        self.value = value
        self.leadingText = leadingText
        switch kind {
        case .inline:
            lineCount = 1
        case .block:
            lineCount = value.isEmpty ? 0 : value.split(separator: "\n", omittingEmptySubsequences: false).count
        }
        var hasher = Hasher()
        hasher.combine(kind)
        hasher.combine(value)
        fingerprint = hasher.finalize()
    }

    public var description: String { "NoteSecret(\(id), \(kind), \(lineCount) lines)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "kind": kind, "lineCount": lineCount]) }
}

/// The result of reading a note body for secrets (Story 15.4).
///
/// Parsed with swift-markdown (AD-16): fenced ```` ```secret ```` blocks come from the Markdown tree; `||…||` is
/// then read from the source, outside code blocks, inline code and HTML, so the value keeps its exact
/// characters (`*`, `_`, `#`, `\` are not Markdown-interpreted). A `||…||` spans one line only and holds at
/// least one non-blank character. In a table, `||` with nothing or only spaces between is an empty cell, and a
/// value never holds an unescaped `|` (it would cross cells).
public struct NoteSecretDocument: Hashable, Sendable {
    /// A piece of the body in source order.
    public enum Segment: Hashable, Sendable {
        /// Text between secrets (Markdown source).
        case text(String)
        case secret(NoteSecret)
    }

    public let segments: [Segment]

    /// The secrets in source order.
    public let secrets: [NoteSecret]

    /// Number of secrets.
    public var count: Int { secrets.count }

    /// The body with every secret removed: what a summary may show.
    public var textWithoutSecrets: String {
        segments.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
    }

    public init(body: String) {
        let source = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let bytes = Array(source.utf8)
        let found = Self.find(in: source, bytes: bytes)
        var segments: [Segment] = []
        var secrets: [NoteSecret] = []
        var cursor = 0
        for (position, item) in found.enumerated() {
            if item.range.lowerBound > cursor {
                segments.append(.text(Self.string(bytes, cursor..<item.range.lowerBound)))
            }
            let lineStart = bytes[..<item.range.lowerBound].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            let before = found[..<position].map(\.range)
            let leading =
                item.kind == .inline
                ? Self.label(Self.string(bytes, lineStart..<item.range.lowerBound, excluding: before)) : ""
            let secret = NoteSecret(id: secrets.count, kind: item.kind, value: item.value, leadingText: leading)
            secrets.append(secret)
            segments.append(.secret(secret))
            cursor = item.range.upperBound
        }
        if cursor < bytes.count { segments.append(.text(Self.string(bytes, cursor..<bytes.count))) }
        self.segments = segments
        self.secrets = secrets
    }

    // MARK: Finding

    private static let maxLabel = 40

    private static func string(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }

    /// The bytes of `range` that lie outside `excluded`, as text.
    private static func string(_ bytes: [UInt8], _ range: Range<Int>, excluding excluded: [Range<Int>]) -> String {
        let kept = range.filter { offset in !excluded.contains { $0.contains(offset) } }.map { bytes[$0] }
        return String(decoding: kept, as: UTF8.self)
    }

    /// The text before a secret on its line, without the secrets that come before it, trimmed to its last
    /// ``maxLabel`` characters.
    private static func label(_ line: String) -> String {
        let text = line.replacingOccurrences(of: "||", with: " ")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.suffix(maxLabel))
    }

    fileprivate static func find(in source: String, bytes: [UInt8]) -> [FoundSecret] {
        let document = Document(parsing: source)
        var walker = SecretWalker(bytes: bytes)
        walker.visit(document)
        let inline = Self.inlineSecrets(
            bytes: bytes, excluded: walker.excluded + walker.blocks.map(\.range), tables: walker.tables)
        return (walker.blocks + inline).sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    fileprivate static func inlineSecrets(
        bytes: [UInt8], excluded: [Range<Int>], tables: [Range<Int>]
    ) -> [FoundSecret] {
        var result: [FoundSecret] = []
        let bar = UInt8(ascii: "|")
        var index = 0
        while index + 1 < bytes.count {
            guard bytes[index] == bar, bytes[index + 1] == bar, !isExcluded(index, excluded) else {
                index += 1
                continue
            }
            // The closing bars: the next `||` on the same line, outside excluded ranges.
            var end = index + 2
            var closing: Int?
            while end + 1 < bytes.count, bytes[end] != 0x0A {
                if isExcluded(end, excluded) { break }
                if bytes[end] == bar, bytes[end + 1] == bar {
                    closing = end
                    break
                }
                end += 1
            }
            guard let closing, closing > index + 2 else {
                index += 2
                continue
            }
            let value = string(bytes, (index + 2)..<closing)
            let crossesCells = isExcluded(index, tables) && hasCellBar(bytes, (index + 2)..<closing)
            if value.allSatisfy(\.isWhitespace) || crossesCells {
                index += 2
                continue
            }
            result.append(FoundSecret(kind: .inline, range: index..<(closing + 2), value: value))
            index = closing + 2
        }
        return result
    }

    /// Whether the range holds a `|` that is not escaped: a table cell boundary.
    private static func hasCellBar(_ bytes: [UInt8], _ range: Range<Int>) -> Bool {
        range.contains { bytes[$0] == UInt8(ascii: "|") && ($0 == 0 || bytes[$0 - 1] != UInt8(ascii: "\\")) }
    }

    private static func isExcluded(_ offset: Int, _ ranges: [Range<Int>]) -> Bool {
        ranges.contains { $0.contains(offset) }
    }
}

/// A secret located in the source, by UTF-8 byte range.
private struct FoundSecret {
    var kind: NoteSecret.Kind
    var range: Range<Int>
    var value: String
}

/// Collects the ```` ```secret ```` blocks, the source ranges where `||` is not a secret and the table ranges
/// (where `||` can be an empty cell).
private struct SecretWalker: MarkupWalker {
    let bytes: [UInt8]
    let lineStarts: [Int]
    var blocks: [FoundSecret] = []
    var excluded: [Range<Int>] = []
    var tables: [Range<Int>] = []

    init(bytes: [UInt8]) {
        self.bytes = bytes
        var starts = [0]
        for (offset, byte) in bytes.enumerated() where byte == 0x0A { starts.append(offset + 1) }
        lineStarts = starts
    }

    private func byteRange(of markup: any Markup) -> Range<Int>? {
        guard let range = markup.range else { return nil }
        guard range.lowerBound.line >= 1, range.upperBound.line >= 1,
            range.lowerBound.line <= lineStarts.count, range.upperBound.line <= lineStarts.count
        else { return nil }
        let lower = lineStarts[range.lowerBound.line - 1] + range.lowerBound.column - 1
        let upper = lineStarts[range.upperBound.line - 1] + range.upperBound.column - 1
        guard lower >= 0, lower <= upper, upper <= bytes.count else { return nil }
        return lower..<upper
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        guard let range = byteRange(of: codeBlock) else { return }
        // The language is the first word of the info string (CommonMark): ```` ```secret prod ```` is a secret block.
        let language = codeBlock.language?.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
        if language == "secret" {
            var value = codeBlock.code
            if value.hasSuffix("\n") { value.removeLast() }
            blocks.append(FoundSecret(kind: .block, range: range, value: value))
        } else {
            excluded.append(range)
        }
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
        if let range = byteRange(of: inlineCode) { excluded.append(range) }
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) {
        if let range = byteRange(of: html) { excluded.append(range) }
    }

    mutating func visitInlineHTML(_ html: InlineHTML) {
        if let range = byteRange(of: html) { excluded.append(range) }
    }

    mutating func visitTable(_ table: Markdown.Table) {
        if let range = byteRange(of: table) { tables.append(range) }
        descendInto(table)
    }
}
