import Foundation
import ModuleKit
import Testing

@testable import Shelf

/// The reference-mode fallback chain: scoped bookmark, plain bookmark, copy. Real `ShelfStore` on a temp
/// folder, the default config values (`mode = "reference"`, `ttl = "7d"`), a real file.
@MainActor @Suite struct BookmarkFallbackTests {
    private func item(_ h: TabHarness, name: String) throws -> ShelfItem {
        try #require(h.module.items.first { $0.name == name })
    }

    /// The item shows in the tab snapshot and its file opens (Quick Look, drag out and reveal share `openFile`).
    private func expectReachable(_ h: TabHarness, _ name: String, contents: String) throws {
        let row = try #require(h.module.tabSnapshot().rows.first { $0.name == name })
        let access = try #require(h.module.openFile(row.id))
        defer { access.close() }
        #expect(try String(contentsOf: access.url, encoding: .utf8) == contents)
    }

    @Test func scopedBookmarkIsTheFirstAttempt() async throws {
        let h = TabHarness()
        try await h.start()
        let file = makeFile("photo.jpg", contents: "jpg")
        #expect(await h.stash(file).isAccepted)
        let stored = try item(h, name: "photo.jpg")
        #expect(stored.mode == .reference && stored.bookmark != nil && stored.plainBookmark == nil)
        #expect(h.base.scope.plainBookmarks == 0)
        let starts = h.base.scope.starts
        try expectReachable(h, "photo.jpg", contents: "jpg")
        #expect(h.base.scope.starts == starts + 1 && h.base.scope.stops == h.base.scope.starts)
    }

    @Test func plainBookmarkIsUsedWhenTheScopedOneFails() async throws {
        let h = TabHarness()
        try await h.start()
        h.base.scope.failScoped = true
        #expect(await h.stash(makeFile("notes.md", contents: "# md")).isAccepted)
        let stored = try item(h, name: "notes.md")
        #expect(stored.mode == .reference && stored.bookmark != nil && stored.plainBookmark == true)
        #expect(h.base.scope.plainBookmarks == 1)
        #expect(stored.expiresAt == h.base.clock.now.addingTimeInterval(7 * 86_400))
        let starts = h.base.scope.starts
        try expectReachable(h, "notes.md", contents: "# md")
        #expect(h.base.scope.starts == starts, "no scope is started for a plain bookmark")
        #expect(h.base.context.fakeNotifier.posted.isEmpty)
    }

    @Test func plainBookmarkSurvivesAnIndexReload() async throws {
        let storage = FakeStorage()
        let first = ShelfHarness(storage: storage)
        first.scope.failScoped = true
        try await first.start()
        _ = await first.drop(ShelfHarness.files(makeFile("a.txt", contents: "a")))
        let second = ShelfHarness(storage: storage)
        try await second.start()
        let stored = try #require(second.module.items.first)
        #expect(stored.plainBookmark == true)
        let url = try await #require(second.module.store).withSecurityScopedAccess(stored.id) { $0 }
        #expect(url.lastPathComponent == "a.txt")
        #expect(second.scope.starts == 0)
    }

    @Test func copyIsUsedWhenBothBookmarksFail() async throws {
        let h = TabHarness()
        try await h.start()
        h.base.scope.failBookmarks = true
        let file = makeFile("report.pdf", contents: "pdf!")
        #expect(await h.stash(file).isAccepted)
        let stored = try item(h, name: "report.pdf")
        #expect(stored.mode == .copy && stored.bookmark == nil)
        #expect(stored.relativePath == "items/\(stored.id.uuidString)/report.pdf")
        #expect(stored.size == 4)
        #expect(stored.expiresAt == h.base.clock.now.addingTimeInterval(7 * 86_400))
        #expect(FileManager.default.fileExists(atPath: file.path), "the original stays")
        try expectReachable(h, "report.pdf", contents: "pdf!")
        #expect(h.base.context.fakeNotifier.posted.isEmpty)
        #expect(h.base.context.fakeActivity.entries.isEmpty)
    }

    @Test func totalFailureRaisesOneSetupProblemAndAddsNothing() async throws {
        let h = TabHarness()
        try await h.start()
        h.base.scope.failBookmarks = true
        // A plain file named `items` in the module folder makes the copy fail too.
        let items = h.base.context.fakeStorage.directory.appendingPathComponent("items")
        try Data().write(to: items)
        let result = await h.stash(makeFile("a.jpg"))
        #expect(result.readoutText == "NOT STASHED")
        #expect(h.module.items.isEmpty)
        #expect(h.module.tabSnapshot().rows.isEmpty)
        let posted = h.base.context.fakeNotifier.posted
        #expect(posted.count == 1)
        let event = try #require(posted.first)
        #expect(event.kind == "setup.problem")
        #expect(event.category == "SHELF")
        #expect(event.action == .openSettings(pane: "shelf"))
        #expect(event.body?.contains(":") == true)
        let entry = try #require(h.base.context.fakeActivity.entries.first)
        #expect(entry.detail["reason"] == "bookmarkFailed")
        #expect(entry.detail["cause"]?.split(separator: " ").count == 3)
    }

    @Test func unreadableFileDoesNotRaiseASetupProblem() async throws {
        let h = TabHarness()
        try await h.start()
        let gone = makeFile("gone.txt")
        try FileManager.default.removeItem(at: gone)
        #expect(await h.stash(gone).readoutText == "NOT STASHED")
        #expect(h.base.context.fakeNotifier.posted.isEmpty)
    }

    @Test func pasteAndDropShareTheStashAndTheFallback() async throws {
        let h = TabHarness()
        try await h.start()
        h.base.scope.failBookmarks = true
        let directory = h.base.context.fakeDropZones
        let dropped = makeFile("dropped.jpg", contents: "d")
        let pasted = makeFile("pasted.md", contents: "p")
        directory.clipboard = DropPayload(urls: [pasted], modifiers: [], source: .paste)
        #expect(await h.stash(dropped).isAccepted)
        _ = await h.module.paste()
        // The host runs the Stash zone's handler with the pasted payload.
        let call = try #require(directory.performed.first)
        #expect(call.zoneID == ShelfModule.stashZoneID && call.payload.source == .paste)
        #expect(await h.module.stashZone.handler(call.payload).isAccepted)
        #expect(Set(h.module.tabSnapshot().rows.map(\.name)) == ["dropped.jpg", "pasted.md"])
        #expect(h.module.items.allSatisfy { $0.mode == .copy })
    }

    @Test func stalePlainBookmarkIsRefreshedAsAPlainOne() async throws {
        let h = TabHarness()
        try await h.start()
        h.base.scope.failScoped = true
        await h.stash(makeFile("s.txt", contents: "s"))
        h.base.scope.reportStale = true
        let id = try #require(h.module.items.first?.id)
        _ = try await #require(h.module.store).withSecurityScopedAccess(id) { $0 }
        #expect(h.base.scope.plainBookmarks == 2)
    }

    @Test func logLinesCarryNoPathOrName() {
        let secret = "/Users/me/Secret Report.pdf"
        let error = NSError(
            domain: NSCocoaErrorDomain, code: 256, userInfo: [NSFilePathErrorKey: secret, NSURLErrorKey: secret])
        for step in ["bookmark (scoped)", "bookmark (plain)", "copy fallback"] {
            let line = StashCause.logLine(step, StashCause(error))
            #expect(line == "Stash \(step) failed: NSCocoaErrorDomain:256")
        }
        let problem = ShelfModule.stashProblem(causes: "NSCocoaErrorDomain:256")
        #expect(problem.body == "Vigie could not keep a reference or a copy of it (NSCocoaErrorDomain:256).")
    }
}
