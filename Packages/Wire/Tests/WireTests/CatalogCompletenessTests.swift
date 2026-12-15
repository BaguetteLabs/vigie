import Foundation
import Testing

/// Every String Catalog in the repo carries a French (`fr`) localization for each translatable key, with the
/// same format specifiers and plural forms as `en`. Catalogs not yet translated are listed in `pending`;
/// the list shrinks as catalogs are done, and a catalog missing from both places fails.
@Suite struct CatalogCompletenessTests {
    /// Repo-relative paths of catalogs that still lack French. A catalog in this list that is complete fails
    /// too, so the entry gets removed.
    static let pending: Set<String> = [
        "App/Resources/InfoPlist.xcstrings",
        "App/Resources/Localizable.xcstrings",
        "Packages/Adapters/Claude/Sources/ClaudeAdapter/Resources/Localizable.xcstrings",
        "Packages/Adapters/Codex/Sources/CodexAdapter/Resources/Localizable.xcstrings",
        "Packages/AgentKit/Sources/AgentKit/Resources/Localizable.xcstrings",
        "Packages/ModuleKit/Sources/ModuleKit/Resources/Localizable.xcstrings",
        "Packages/Modules/AgentsSessions/Sources/AgentsSessions/Resources/Localizable.xcstrings",
        "Packages/Modules/AgentsUsage/Sources/AgentsUsage/Resources/Localizable.xcstrings",
        "Packages/Modules/Calendar/Sources/Calendar/Resources/Localizable.xcstrings",
        "Packages/Modules/Integrations/Sources/Integrations/Resources/Localizable.xcstrings",
        "Packages/Modules/Notes/Sources/Notes/Resources/Localizable.xcstrings",
        "Packages/Modules/Shelf/Sources/Shelf/Resources/Localizable.xcstrings",
        "Packages/Modules/Time/Sources/Time/Resources/Localizable.xcstrings",
        "Packages/Terminals/Generic/Sources/GenericTerminal/Resources/Localizable.xcstrings",
        "Packages/Terminals/Ghostty/Sources/GhosttyTerminal/Resources/Localizable.xcstrings",
        "Packages/Terminals/ITerm/Sources/ITermTerminal/Resources/Localizable.xcstrings",
        "Packages/Terminals/TerminalApp/Sources/TerminalAppTerminal/Resources/Localizable.xcstrings",
        "Packages/Terminals/Warp/Sources/WarpTerminal/Resources/Localizable.xcstrings",
        "Packages/VigieCLI/Sources/VigieCLI/Resources/Localizable.xcstrings",
        "Packages/VigieCore/Sources/VigieCore/Resources/Config.xcstrings",
        "Packages/VigieCore/Sources/VigieCore/Resources/Localizable.xcstrings",
        "Packages/VigieUI/Sources/VigieUI/Resources/Localizable.xcstrings",
        "Packages/Wire/Sources/Wire/Resources/Localizable.xcstrings",
    ]

    static func repoRoot(from file: String = #filePath) -> URL? {
        var dir = URL(fileURLWithPath: file).deletingLastPathComponent()
        let fm = FileManager.default
        while dir.path != "/" {
            if fm.fileExists(atPath: dir.appendingPathComponent("Packages").path),
                fm.fileExists(atPath: dir.appendingPathComponent("App").path)
            {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    static func catalogs(in root: URL) -> [URL] {
        var found: [URL] = []
        for top in ["Packages", "App"] {
            guard
                let walker = FileManager.default.enumerator(
                    at: root.appendingPathComponent(top), includingPropertiesForKeys: nil)
            else { continue }
            for case let url as URL in walker {
                let name = url.lastPathComponent
                if name.hasPrefix(".build") || name == ".worktrees" || name == "DerivedData" || name == ".swiftpm" {
                    walker.skipDescendants()
                    continue
                }
                if url.pathExtension == "xcstrings" { found.append(url) }
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// `path -> value` of every string unit under a localization (plain, plural, substitution plural).
    static func leaves(_ node: [String: Any], path: String = "") -> [String: String] {
        var result: [String: String] = [:]
        if let unit = node["stringUnit"] as? [String: Any], let value = unit["value"] as? String {
            result[path] = value
        }
        if let plural = (node["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            for (form, child) in plural {
                guard let child = child as? [String: Any] else { continue }
                result.merge(leaves(child, path: path + "plural.\(form);")) { $1 }
            }
        }
        if let subs = node["substitutions"] as? [String: Any] {
            for (name, sub) in subs {
                guard let sub = sub as? [String: Any] else { continue }
                result.merge(leaves(sub, path: path + "sub.\(name);")) { $1 }
            }
        }
        return result
    }

    static func specifiers(_ text: String) -> [String] {
        let pattern = #"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|z|q)?[@dDuUxXoOfeEgGcCsSpaAi]|%#@\w+@|%arg"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { String(text[Range($0.range, in: text)!]) }.sorted()
    }

    /// The problems of one catalog; empty means complete.
    static func problems(in url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let strings = root["strings"] as? [String: Any]
        else { return ["unreadable catalog"] }
        var issues: [String] = []
        for (key, entry) in strings.sorted(by: { $0.key < $1.key }) {
            guard let entry = entry as? [String: Any] else { continue }
            if entry["shouldTranslate"] as? Bool == false { continue }
            let locs = entry["localizations"] as? [String: Any] ?? [:]
            guard let en = locs["en"] as? [String: Any] else { continue }
            guard let fr = locs["fr"] as? [String: Any] else {
                issues.append("\(key): no fr")
                continue
            }
            let enLeaves = leaves(en)
            let frLeaves = leaves(fr)
            for (path, enValue) in enLeaves {
                guard let frValue = frLeaves[path], !frValue.isEmpty else {
                    issues.append("\(key): fr lacks \(path.isEmpty ? "value" : path)")
                    continue
                }
                if specifiers(enValue) != specifiers(frValue) {
                    issues.append("\(key) [\(path)]: placeholders differ")
                }
            }
        }
        return issues
    }

    @Test func everyCatalogIsFrenchOrPending() throws {
        let root = try #require(Self.repoRoot())
        let all = Self.catalogs(in: root)
        #expect(!all.isEmpty)
        var seenPending: Set<String> = []
        for url in all {
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let issues = try Self.problems(in: url)
            if Self.pending.contains(relative) {
                seenPending.insert(relative)
                #expect(!issues.isEmpty, "\(relative) is complete: remove it from `pending`")
            } else {
                #expect(issues.isEmpty, "\(relative): \(issues.prefix(10))")
            }
        }
        let stray = Self.pending.subtracting(seenPending)
        #expect(stray.isEmpty, "pending entries without a catalog: \(stray)")
    }
}
