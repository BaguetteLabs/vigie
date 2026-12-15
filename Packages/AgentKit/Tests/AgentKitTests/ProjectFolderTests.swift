import Foundation
import Testing

@testable import AgentKit

/// A fake disk: directories and text files by absolute path.
struct FakeProjectFileSystem: ProjectFileSystem {
    var directories: Set<String> = []
    var files: [String: String] = [:]

    func isDirectory(_ path: String) -> Bool? {
        if directories.contains(path) { return true }
        return files[path] == nil ? nil : false
    }

    func readTextFile(_ path: String) -> String? { files[path] }
}

@Suite struct ProjectFolderTests {
    static func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }

    @Test func nameIsTheLastComponent() {
        #expect(ProjectFolder.name(of: Self.url("/Users/me/www/vigie")) == "vigie")
        #expect(ProjectFolder.name(of: Self.url("/Users/me/www/vigie/")) == "vigie")
        #expect(ProjectFolder.name(of: Self.url("/")) == nil)
        #expect(ProjectFolder.name(of: nil) == nil)
    }

    @Test func projectDirWinsOverTheSessionStartCwd() {
        let pinned = ProjectFolder.pinnedFolder(
            projectDir: Self.url("/repo"), sessionStartCwd: Self.url("/repo/sub"))
        #expect(pinned?.path == "/repo")
        #expect(
            ProjectFolder.pinnedFolder(projectDir: nil, sessionStartCwd: Self.url("/repo/sub"))?.path == "/repo/sub")
        #expect(ProjectFolder.pinnedFolder(projectDir: nil, sessionStartCwd: nil) == nil)
    }

    @Test func aWorktreeResolvesToItsMainRepository() {
        let fs = FakeProjectFileSystem(
            directories: ["/Users/me/www/vigie/.git"],
            files: [
                "/Users/me/www/vigie/.worktrees/diagnostics/.git":
                    "gitdir: /Users/me/www/vigie/.git/worktrees/diagnostics\n"
            ])
        let root = ProjectFolder.repositoryRoot(
            containing: Self.url("/Users/me/www/vigie/.worktrees/diagnostics"), fileSystem: fs)
        #expect(ProjectFolder.name(of: root) == "vigie")
    }

    @Test func aSubfolderOfAWorktreeResolvesToTheMainRepository() {
        let fs = FakeProjectFileSystem(
            files: ["/r/wt/.git": "gitdir: /r/main/.git/worktrees/wt"])
        let root = ProjectFolder.repositoryRoot(containing: Self.url("/r/wt/src/deep"), fileSystem: fs)
        #expect(root.path == "/r/main")
    }

    @Test func aRelativeGitdirResolvesAgainstTheWorktree() {
        let fs = FakeProjectFileSystem(files: ["/r/wt/.git": "gitdir: ../main/.git/worktrees/wt"])
        #expect(ProjectFolder.repositoryRoot(containing: Self.url("/r/wt"), fileSystem: fs).path == "/r/main")
    }

    @Test func aSubmoduleGitFileKeepsTheSubmoduleFolder() {
        let fs = FakeProjectFileSystem(files: ["/r/sub/.git": "gitdir: ../.git/modules/sub"])
        #expect(ProjectFolder.repositoryRoot(containing: Self.url("/r/sub/lib"), fileSystem: fs).path == "/r/sub")
    }

    @Test func aNestedFolderResolvesToTheGitRoot() {
        let fs = FakeProjectFileSystem(directories: ["/Users/me/www/weekpal/.git"])
        let root = ProjectFolder.repositoryRoot(
            containing: Self.url("/Users/me/www/weekpal/apps/web/src"), fileSystem: fs)
        #expect(ProjectFolder.name(of: root) == "weekpal")
    }

    @Test func withoutGitTheCwdBasenameIsTheProject() {
        let root = ProjectFolder.repositoryRoot(
            containing: Self.url("/Users/me/notes/ideas"), fileSystem: FakeProjectFileSystem())
        #expect(root.path == "/Users/me/notes/ideas")
        #expect(ProjectFolder.name(of: root) == "ideas")
    }

    @Test func anUnreadableGitFileKeepsTheFolder() {
        let fs = FakeProjectFileSystem(files: ["/r/x/.git": "garbage"])
        #expect(ProjectFolder.repositoryRoot(containing: Self.url("/r/x/y"), fileSystem: fs).path == "/r/x")
    }

    @Test func aSymlinkedPathIsWalkedAsWritten() {
        // `/Users/me/link` points at a repository: the disk answers for `/Users/me/link/.git` (symlinks are
        // followed), so the project is named after the path the user typed.
        let fs = FakeProjectFileSystem(directories: ["/Users/me/link/.git"])
        let root = ProjectFolder.repositoryRoot(containing: Self.url("/Users/me/link/src"), fileSystem: fs)
        #expect(ProjectFolder.name(of: root) == "link")
    }

    @Test func dotSegmentsAreStandardized() {
        let fs = FakeProjectFileSystem(directories: ["/r/app/.git"])
        #expect(
            ProjectFolder.repositoryRoot(containing: Self.url("/r/app/src/../lib/."), fileSystem: fs).path == "/r/app")
    }

    @Test func aProjectDirectoryMustBeAnAbsoluteExistingDirectory() {
        let fs = FakeProjectFileSystem(directories: ["/repo"], files: ["/note.txt": "x"])
        #expect(ProjectFolder.existingProjectDirectory("/repo", fileSystem: fs)?.path == "/repo")
        for bad in [nil, "", "repo", "./repo", "/missing", "/note.txt"] {
            #expect(ProjectFolder.existingProjectDirectory(bad, fileSystem: fs) == nil, "\(bad ?? "nil")")
        }
    }
}
