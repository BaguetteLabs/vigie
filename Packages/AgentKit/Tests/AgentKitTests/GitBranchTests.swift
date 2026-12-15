import Foundation
import Testing

@testable import AgentKit

@Suite struct GitBranchTests {
    static func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
    static let hash = "3f2a9c1d8e7b6a5f4e3d2c1b0a9f8e7d6c5b4a39"

    @Test func aBranchRefGivesTheBranchName() {
        let fs = FakeProjectFileSystem(
            directories: ["/r/.git"], files: ["/r/.git/HEAD": "ref: refs/heads/feat/peek-branch\n"])
        #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: fs) == "feat/peek-branch")
    }

    @Test func aNestedFolderFindsTheRepositoryHead() {
        let fs = FakeProjectFileSystem(directories: ["/r/.git"], files: ["/r/.git/HEAD": "ref: refs/heads/main\n"])
        #expect(GitBranch.current(containing: Self.url("/r/apps/web"), fileSystem: fs) == "main")
    }

    @Test func aDetachedHeadGivesTheShortHash() {
        let fs = FakeProjectFileSystem(directories: ["/r/.git"], files: ["/r/.git/HEAD": Self.hash + "\n"])
        #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: fs) == "3f2a9c1")
    }

    @Test func aWorktreeReadsItsOwnHead() {
        let fs = FakeProjectFileSystem(
            directories: ["/r/.git"],
            files: [
                "/r/.git/HEAD": "ref: refs/heads/main\n",
                "/r/.worktrees/wt/.git": "gitdir: /r/.git/worktrees/wt\n",
                "/r/.git/worktrees/wt/HEAD": "ref: refs/heads/fix/wt-branch\n",
            ])
        #expect(GitBranch.current(containing: Self.url("/r/.worktrees/wt/Packages"), fileSystem: fs) == "fix/wt-branch")
    }

    @Test func aRelativeGitdirResolvesFromTheWorktreeFolder() {
        let fs = FakeProjectFileSystem(
            files: [
                "/r/wt/.git": "gitdir: ../.git/worktrees/wt\n",
                "/r/.git/worktrees/wt/HEAD": "ref: refs/heads/topic\n",
            ])
        #expect(GitBranch.current(containing: Self.url("/r/wt"), fileSystem: fs) == "topic")
    }

    @Test func noGitGivesNil() {
        #expect(GitBranch.current(containing: Self.url("/tmp/notes"), fileSystem: FakeProjectFileSystem()) == nil)
    }

    @Test func anUnreadableOrOddHeadGivesNil() {
        let missing = FakeProjectFileSystem(directories: ["/r/.git"])
        #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: missing) == nil)
        for text in ["", "ref: refs/tags/v1\n", "garbage", "ref: refs/heads/\n"] {
            let fs = FakeProjectFileSystem(directories: ["/r/.git"], files: ["/r/.git/HEAD": text])
            #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: fs) == nil)
        }
        let brokenWorktree = FakeProjectFileSystem(files: ["/w/.git": "not a gitdir line"])
        #expect(GitBranch.current(containing: Self.url("/w"), fileSystem: brokenWorktree) == nil)
    }

    @Test func controlCharactersAreStrippedFromTheBranch() {
        let fs = FakeProjectFileSystem(
            directories: ["/r/.git"],
            files: ["/r/.git/HEAD": "ref: refs/heads/fe\u{1B}[31mat\u{9B}-\u{7}x\u{202E}y\n"])
        #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: fs) == "fe[31mat-xy")
    }

    @Test func aLongBranchIsCutAtACharacterBoundary() {
        let name = String(repeating: "é", count: 200)  // 400 bytes
        let fs = FakeProjectFileSystem(directories: ["/r/.git"], files: ["/r/.git/HEAD": "ref: refs/heads/\(name)\n"])
        let branch = GitBranch.current(containing: Self.url("/r"), fileSystem: fs)
        #expect(branch == String(repeating: "é", count: 127))  // 254 bytes: the next é would pass 255
        #expect((branch?.utf8.count ?? 0) <= 255)
    }

    @Test func aBranchOfOnlyControlCharactersGivesNil() {
        let fs = FakeProjectFileSystem(
            directories: ["/r/.git"], files: ["/r/.git/HEAD": "ref: refs/heads/\u{1B}\u{7}\n"])
        #expect(GitBranch.current(containing: Self.url("/r"), fileSystem: fs) == nil)
    }
}

/// A FIFO named `HEAD` or `.git` must be refused without being opened for a blocking read.
@Suite struct SpecialFileTests {
    func makeRepo() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vigie-fifo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func aFIFOHeadGivesNilWithoutBlocking() throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(mkfifo(root.appendingPathComponent(".git/HEAD").path, 0o644) == 0)
        #expect(GitBranch.current(containing: root, fileSystem: DiskProjectFileSystem()) == nil)
    }

    @Test func aFIFOGitFileGivesNilAndTheRepositoryFallsBackToTheFolder() throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(mkfifo(root.appendingPathComponent(".git").path, 0o644) == 0)
        #expect(GitBranch.current(containing: root, fileSystem: DiskProjectFileSystem()) == nil)
        #expect(
            ProjectFolder.repositoryRoot(containing: root, fileSystem: DiskProjectFileSystem()).standardizedFileURL
                == root.standardizedFileURL)
    }

    @Test func aRegularFileStillReads() throws {
        let root = try makeRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("HEAD")
        try Data("ref: refs/heads/main\n".utf8).write(to: file)
        #expect(DiskProjectFileSystem().readTextFile(file.path) == "ref: refs/heads/main\n")
    }
}
