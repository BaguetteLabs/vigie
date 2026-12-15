import Darwin
import Foundation

/// Read-only file system access for finding a project folder. Injected, so tests use a fake and the app never
/// reads the disk on the main actor.
public protocol ProjectFileSystem: Sendable {
    /// Whether `path` is a directory (`true`), a file (`false`), or missing (`nil`). Follows symlinks.
    func isDirectory(_ path: String) -> Bool?
    /// The first 4 KB of the file at `path` as text, nil when unreadable. Used for a git worktree's `.git` file
    /// and for `HEAD`.
    func readTextFile(_ path: String) -> String?
}

/// The disk.
public struct DiskProjectFileSystem: ProjectFileSystem {
    public init() {}

    public func isDirectory(_ path: String) -> Bool? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue
    }

    /// Reads only a regular file, and never blocks: the open is non-blocking and the type is checked on the open
    /// descriptor, so a FIFO or device named `.git` or `HEAD` (or swapped in meanwhile) is refused unread.
    public func readTextFile(_ path: String) -> String? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        // A worktree's `.git` file is one short line.
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(descriptor, &buffer, buffer.count)
        guard count >= 0 else { return nil }
        return String(bytes: buffer[..<count], encoding: .utf8)
    }
}

/// Which folder names a session's project: the folder the agent was launched in, not wherever it moved later.
///
/// Order: the agent's own project directory (Claude Code's `CLAUDE_PROJECT_DIR`), else the `cwd` of the first
/// `session.start` Vigie saw (``pinnedFolder(projectDir:sessionStartCwd:)``), else, when Vigie first met the
/// session mid-way, the repository containing the `cwd` (``repositoryRoot(containing:fileSystem:)``).
public enum ProjectFolder {
    /// The directory `CLAUDE_PROJECT_DIR`-style input names, or nil: it must be an absolute path to an existing
    /// directory (through `fileSystem`, no disk access of its own). Anything else is ignored, so the `cwd` rule decides.
    public static func existingProjectDirectory(_ path: String?, fileSystem: any ProjectFileSystem) -> URL? {
        guard let path, path.hasPrefix("/"), fileSystem.isDirectory(path) == true else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The folder to pin when an event arrives, no file access: `projectDir` when the event carries it, else the
    /// `cwd` of a `session.start`, else nil (the repository lookup then decides).
    public static func pinnedFolder(projectDir: URL?, sessionStartCwd: URL?) -> URL? {
        projectDir ?? sessionStartCwd
    }

    /// The project name: the last path component of `folder`; nil for an empty path or `/`.
    public static func name(of folder: URL?) -> String? {
        guard let folder else { return nil }
        let name = folder.standardizedFileURL.lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }

    /// The repository folder for a session first seen in `cwd`:
    /// 1. a git worktree (`.git` is a file reading `gitdir: <repo>/.git/worktrees/<name>`) gives the main
    ///    repository folder;
    /// 2. else the nearest folder above (or at) `cwd` that holds `.git`;
    /// 3. else `cwd` itself.
    ///
    /// Reads the disk: call it off the main actor.
    public static func repositoryRoot(containing cwd: URL, fileSystem: any ProjectFileSystem) -> URL {
        let start = cwd.standardizedFileURL
        var folder = start
        for _ in 0..<64 {
            let marker = folder.appendingPathComponent(".git").path
            switch fileSystem.isDirectory(marker) {
            case true?:
                return folder
            case false?:
                return mainRepository(ofWorktree: folder, gitFile: marker, fileSystem: fileSystem) ?? folder
            case nil:
                break
            }
            let parent = folder.deletingLastPathComponent()
            if parent.path == folder.path || folder.path == "/" { break }
            folder = parent
        }
        return start
    }

    /// `/repo` for `gitdir: /repo/.git/worktrees/name`; nil for any other `.git` file (a submodule).
    private static func mainRepository(
        ofWorktree folder: URL, gitFile: String, fileSystem: any ProjectFileSystem
    ) -> URL? {
        guard let text = fileSystem.readTextFile(gitFile),
            let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let value = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return nil }
        let gitDirectory =
            value.hasPrefix("/")
            ? URL(fileURLWithPath: value, isDirectory: true)
            : URL(fileURLWithPath: value, isDirectory: true, relativeTo: folder)
        let components = gitDirectory.standardizedFileURL.pathComponents
        guard
            let index = components.indices.dropLast().last(where: {
                components[$0] == ".git" && components[$0 + 1] == "worktrees"
            }), index > 0
        else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<index])), isDirectory: true)
    }
}
