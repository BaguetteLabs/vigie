import Foundation

/// Finds one top-level key of a `config.toml` and reads its string-array value (Story 8.1). Not a TOML parser:
/// it walks the text far enough to know where each top-level `key = value` starts and ends (strings, comments,
/// nested brackets, multi-line values) and stops at the first `[table]` header. Everything it does not understand
/// makes it throw, so the adapter never edits a file it cannot read.
struct TOMLTopLevel {
    struct Entry {
        let key: String
        /// The whole `key = value` text, first character to last character of the value (no trailing comment).
        let range: Range<String.Index>
        /// The value text, `["a", "b"]` for an array.
        let value: Substring
    }

    struct Unreadable: Error {}

    let text: String
    private(set) var entries: [Entry] = []
    /// Where the first table header (`[x]` or `[[x]]`) begins; nil when the file has none.
    private(set) var firstTable: String.Index?

    init(_ text: String) throws {
        self.text = text
        try scan()
    }

    func entry(_ key: String) -> Entry? { entries.first { $0.key == key } }

    // MARK: Scanning

    private mutating func scan() throws {
        var index = text.startIndex
        let end = text.endIndex
        while index < end {
            skipBlank(&index)
            guard index < end else { break }
            let character = text[index]
            if character == "#" {
                skipLine(&index)
            } else if character == "[" {
                firstTable = index
                return
            } else {
                let start = index
                let key = try readKey(&index)
                skipSpaces(&index)
                guard index < end, text[index] == "=" else { throw Unreadable() }
                index = text.index(after: index)
                skipSpaces(&index)
                let valueStart = index
                let valueEnd = try skipValue(&index)
                entries.append(
                    Entry(key: key, range: start..<valueEnd, value: text[valueStart..<valueEnd]))
                skipSpaces(&index)
                if index < end, text[index] == "#" { skipLine(&index) }
                guard index == end || text[index] == "\n" || text[index] == "\r" else { throw Unreadable() }
            }
        }
    }

    private func skipBlank(_ index: inout String.Index) {
        while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) }
    }

    private func skipSpaces(_ index: inout String.Index) {
        while index < text.endIndex, text[index] == " " || text[index] == "\t" { index = text.index(after: index) }
    }

    private func skipLine(_ index: inout String.Index) {
        while index < text.endIndex, text[index] != "\n" { index = text.index(after: index) }
    }

    /// A bare key (`A-Za-z0-9_-`) or a quoted key; dotted keys are returned whole (`a.b`), so they never match
    /// a plain key.
    private func readKey(_ index: inout String.Index) throws -> String {
        var key = ""
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" || character == "'" {
                key += try readString(&index)
            } else if character.isLetter || character.isNumber || character == "_" || character == "-"
                || character == "."
            {
                key.append(character)
                index = text.index(after: index)
            } else {
                break
            }
            skipSpaces(&index)
            if index < text.endIndex, text[index] == "." {
                key.append(".")
                index = text.index(after: index)
                skipSpaces(&index)
            }
        }
        guard !key.isEmpty else { throw Unreadable() }
        return key
    }

    /// Reads a value of any shape to its end and returns the index just after it.
    private func skipValue(_ index: inout String.Index) throws -> String.Index {
        var depth = 0
        var lastContent = index
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" || character == "'" {
                _ = try readString(&index)
                lastContent = index
                continue
            }
            if character == "#" {
                skipLine(&index)
                continue
            }
            if character == "[" || character == "{" { depth += 1 }
            if character == "]" || character == "}" { depth -= 1 }
            if depth < 0 { throw Unreadable() }
            if character == "\n", depth == 0 { return lastContent }
            index = text.index(after: index)
            if !character.isWhitespace { lastContent = index }
        }
        guard depth == 0 else { throw Unreadable() }
        return lastContent
    }

    /// Reads one string (basic, literal, or the multi-line forms) starting at a quote, returning its value.
    private func readString(_ index: inout String.Index) throws -> String {
        let quote = text[index]
        var cursor = text.index(after: index)
        let triple = text[cursor...].hasPrefix(String(repeating: quote, count: 2))
        if triple { cursor = text.index(cursor, offsetBy: 2) }
        var value = ""
        while cursor < text.endIndex {
            let character = text[cursor]
            if triple {
                if text[cursor...].hasPrefix(String(repeating: quote, count: 3)) {
                    index = text.index(cursor, offsetBy: 3)
                    return value
                }
            } else if character == quote {
                index = text.index(after: cursor)
                return value
            } else if character == "\n" {
                throw Unreadable()
            }
            if quote == "\"", character == "\\" {
                cursor = text.index(after: cursor)
                guard cursor < text.endIndex else { throw Unreadable() }
                let escaped = text[cursor]
                switch escaped {
                case "n": value.append("\n")
                case "t": value.append("\t")
                case "r": value.append("\r")
                case "b": value.append("\u{8}")
                case "f": value.append("\u{C}")
                case "e": value.append("\u{1B}")
                case "\"", "\\": value.append(escaped)
                case "u", "U":
                    let length = escaped == "u" ? 4 : 8
                    let digits = text[text.index(after: cursor)...].prefix(length)
                    guard digits.count == length, let code = UInt32(digits, radix: 16),
                        let scalar = Unicode.Scalar(code)
                    else { throw Unreadable() }
                    value.unicodeScalars.append(scalar)
                    cursor = text.index(cursor, offsetBy: length)
                default: throw Unreadable()
                }
                cursor = text.index(after: cursor)
                continue
            }
            value.append(character)
            cursor = text.index(after: cursor)
        }
        throw Unreadable()
    }

    // MARK: Arrays of strings

    /// The strings of an array value such as `["a", 'b']`; nil when the value is anything else.
    func strings(in entry: Entry) -> [String]? {
        var index = entry.value.startIndex
        let end = entry.value.endIndex
        guard index < end, text[index] == "[" else { return nil }
        index = text.index(after: index)
        var items: [String] = []
        while true {
            skipBlankAndComments(&index, end: end)
            guard index < end else { return nil }
            if text[index] == "]" { return text.index(after: index) == end ? items : nil }
            guard text[index] == "\"" || text[index] == "'", let item = try? readString(&index) else { return nil }
            items.append(item)
            skipBlankAndComments(&index, end: end)
            guard index < end else { return nil }
            if text[index] == "," { index = text.index(after: index) }
        }
    }

    private func skipBlankAndComments(_ index: inout String.Index, end: String.Index) {
        while index < end {
            if text[index].isWhitespace {
                index = text.index(after: index)
            } else if text[index] == "#" {
                skipLine(&index)
            } else {
                return
            }
        }
    }

    // MARK: Writing

    /// A TOML basic string.
    static func quoted(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    static func array(_ items: [String]) -> String {
        "[" + items.map(quoted).joined(separator: ", ") + "]"
    }
}
