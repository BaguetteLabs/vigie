import Foundation

/// The git branch a folder is on, read from `HEAD` through the ``ProjectFileSystem`` seam (no `git` process).
public enum GitBranch {
    /// The branch checked out in the repository or worktree holding `cwd`:
    /// - `ref: refs/heads/<name>` gives `<name>`;
    /// - a detached `HEAD` gives the first 7 characters of the commit hash;
    /// - a worktree (`.git` is a file reading `gitdir: <path>`) reads `<path>/HEAD`, so the branch is the one
    ///   of the worktree `cwd` is in, not of the main repository;
    /// - no git, an unreadable `HEAD` or any other ref gives nil.
    ///
    /// Reads the disk: call it off the main actor.
    public static func current(containing cwd: URL, fileSystem: any ProjectFileSystem) -> String? {
        guard let head = headFile(containing: cwd, fileSystem: fileSystem),
            let text = fileSystem.readTextFile(head),
            let line = text.split(whereSeparator: \.isNewline).first
        else { return nil }
        return parse(String(line))
    }

    /// The branch or short hash named by the first line of a `HEAD` file; nil for anything else.
    static func parse(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let prefix = "ref: refs/heads/"
        if trimmed.hasPrefix(prefix) {
            let name = sanitized(String(trimmed.dropFirst(prefix.count)))
            return name.isEmpty ? nil : name
        }
        let isHash =
            (trimmed.count == 40 || trimmed.count == 64) && trimmed.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        return isHash ? String(trimmed.prefix(7)) : nil
    }

    /// The longest branch name kept, in UTF-8 bytes.
    static let maxNameBytes = 255

    /// `name` without control, format and line-separator characters (C0, C1, DEL, ESC, bidi marks), cut to
    /// ``maxNameBytes`` at a character boundary, so a hostile `HEAD` cannot reach the UI as markup or a flood.
    static func sanitized(_ name: String) -> String {
        let blocked: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        var result = String.UnicodeScalarView()
        var bytes = 0
        for scalar in name.unicodeScalars where !blocked.contains(scalar.properties.generalCategory) {
            let size = String(scalar).utf8.count
            if bytes + size > maxNameBytes { break }
            result.append(scalar)
            bytes += size
        }
        return String(result)
    }

    private static func headFile(containing cwd: URL, fileSystem: any ProjectFileSystem) -> String? {
        var folder = cwd.standardizedFileURL
        for _ in 0..<64 {
            let marker = folder.appendingPathComponent(".git").path
            switch fileSystem.isDirectory(marker) {
            case true?:
                return marker + "/HEAD"
            case false?:
                return worktreeHead(folder: folder, gitFile: marker, fileSystem: fileSystem)
            case nil:
                break
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path || folder.path == "/" { break }
            folder = parent
        }
        return nil
    }

    private static func worktreeHead(folder: URL, gitFile: String, fileSystem: any ProjectFileSystem) -> String? {
        guard let text = fileSystem.readTextFile(gitFile),
            let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let value = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        let gitDirectory =
            value.hasPrefix("/")
            ? URL(fileURLWithPath: value, isDirectory: true)
            : URL(fileURLWithPath: value, isDirectory: true, relativeTo: folder)
        return gitDirectory.standardizedFileURL.appendingPathComponent("HEAD").path
    }
}
