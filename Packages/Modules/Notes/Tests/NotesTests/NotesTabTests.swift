import AppKit
import Foundation
@_spi(Host) import ModuleKit
import SwiftUI
import Testing
import VigieUI

@testable import Notes

/// Story 15.5: the Notes tab (list, search, preview, selection, Privacy mode).
@MainActor @Suite struct NotesTabTests {
    let temp = TempNotes()
    let key = SyncedKey.random()
    let secret = "k7#Qe9-hunter2"

    func note(_ body: String, at seconds: TimeInterval = 0, id: UUID = UUID()) -> Note {
        let date = Date(timeIntervalSince1970: 1_800_000_000 + seconds)
        return Note(id: id, body: body, created: date, modified: date)
    }

    var sample: [Note] {
        [
            note("Staging DB\nHost staging-db.internal ||\(secret)||", at: 30),
            note("Today\nCall bank before 17:00", at: 20),
            note("Café\n```secret\nAWS_KEY=abc\nAWS_SECRET=def\n```\nRotate on Friday", at: 10),
        ]
    }

    // MARK: List

    @Test func theListIsNewestFirstWithTitleEditAndSecretCountOnly() {
        let rows = NotesList.rows(sample, query: "")
        #expect(rows.map(\.title) == ["Staging DB", "Today", "Café"])
        #expect(rows[0].secretCount == 1)
        #expect(rows[0].summaryLine == NoteSummary.line(of: sample[0].body))
        #expect(rows[0].summaryLine.hasSuffix("1 SECRET") || rows[0].summaryLine.contains("SECRET"))
        #expect(rows[2].secretCount == 1)
        #expect(rows[1].secretCount == 0)
        #expect(rows[1].summaryLine == "Call bank before 17:00")
        #expect(rows[0].edited == sample[0].modified)
    }

    @Test func noRowFieldEverCarriesASecretValue() {
        let body = "||\(secret)||\nline two ||\(secret)||\n```secret\n\(secret)\n```"
        let row = NotesListRow(note(body))
        for text in [row.title, row.summaryText, row.summaryLine, row.searchable, row.description] {
            #expect(!text.contains(secret))
        }
        #expect(row.secretCount == 3)
        #expect(!NotesList.displayTitle(of: note(body)).contains(secret))
    }

    @Test func searchReadsTheTitleAndNonSecretTextOnly() {
        #expect(NotesList.rows(sample, query: "bank").map(\.title) == ["Today"])
        #expect(NotesList.rows(sample, query: "STAGING").map(\.title) == ["Staging DB"])
        #expect(NotesList.rows(sample, query: "cafe").map(\.title) == ["Café"])
        #expect(NotesList.rows(sample, query: "friday cafe").map(\.title) == ["Café"])
        #expect(NotesList.rows(sample, query: "hunter2").isEmpty)
        #expect(NotesList.rows(sample, query: "AWS_KEY").isEmpty)
        #expect(NotesList.rows(sample, query: "zzz").isEmpty)
        #expect(NotesList.rows(sample, query: "   ").count == 3)
    }

    @Test func aConflictCopyKeepsItsTitleSuffix() {
        let body = "Wi-Fi\nAtelier"
        var copy = note(body)
        copy.title = NoteStore.conflictTitle(Note.title(of: body))
        #expect(NotesList.displayTitle(of: copy) == copy.title)
        #expect(NotesList.displayTitle(of: copy) != "Wi-Fi")
    }

    // MARK: Selection

    @Test func upDownMoveTheSelectionAndStopAtTheEnds() {
        let ids = (0..<3).map { _ in UUID() }
        #expect(NotesList.valid(nil, in: ids) == ids[0])
        #expect(NotesList.valid(UUID(), in: ids) == ids[0])
        #expect(NotesList.move(nil, by: 1, in: ids) == ids[1])
        #expect(NotesList.move(ids[1], by: 1, in: ids) == ids[2])
        #expect(NotesList.move(ids[2], by: 1, in: ids) == ids[2])
        #expect(NotesList.move(ids[0], by: -1, in: ids) == ids[0])
        #expect(NotesList.move(ids[2], by: -1, in: ids) == ids[1])
        #expect(NotesList.move(nil, by: 1, in: []) == nil)
    }

    // MARK: Edit time

    @Test func theEditTimeIsTheTimeTodayTheWeekdayThisWeekThenTheDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 15, minute: 0))!
        func label(_ date: Date) -> String { NotesList.editedLabel(date, now: now, calendar: calendar, locale: locale) }
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 14, minute: 31))!
        #expect(label(today).contains("2:31"))
        let monday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 9))!
        #expect(label(monday) == "Mon")
        let older = calendar.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 9))!
        #expect(label(older) == "Oct 28")
    }

    // MARK: Preview

    @Test func thePreviewMasksEverySecret() {
        let body = "# Staging\nUser app ||\(secret)||\n```secret\nA=\(secret)\nB=2\n```\n\nRotate"
        let blocks = NotePreviewBlock.blocks(of: body)
        #expect(blocks.count == 5)
        guard case .line(let heading, let level, let code) = blocks[0] else {
            Issue.record("first")
            return
        }
        #expect(level == 1 && !code && heading == [.text("Staging")])
        guard case .line(let pieces, 0, false) = blocks[1] else {
            Issue.record("second")
            return
        }
        #expect(pieces.count == 2)
        guard case .secret(let inline) = pieces[1] else {
            Issue.record("inline")
            return
        }
        #expect(inline.kind == .inline)
        guard case .secretBlock(let block) = blocks[2] else {
            Issue.record("block")
            return
        }
        #expect(block.lineCount == 2)
        #expect(blocks[3] == .blank)
        #expect(blocks[4] == .line([.text("Rotate")], heading: 0, isCode: false))
        // No block carries a secret value as text, and a description never shows one.
        for block in blocks { #expect(!"\(block)".contains(secret)) }
    }

    /// The ids of the secrets the preview draws, in order.
    func drawnSecretIDs(_ blocks: [NotePreviewBlock]) -> [Int] {
        blocks.flatMap { block -> [Int] in
            switch block {
            case .blank: []
            case .secretBlock(let secret): [secret.id]
            case .line(let pieces, _, _):
                pieces.compactMap { if case .secret(let secret) = $0 { secret.id } else { nil } }
            }
        }
    }

    @Test func thePreviewDrawsEachSecretOnceInPlace() {
        let body = [
            "# Staging", "Login app ||\(secret)|| then ||second-one||",
            "| Name | Key |", "|------|-----|", "| db | ||table-secret|| |",
            "```secret", "BLOCK=1", "```", "end",
        ].joined(separator: "\n")
        let blocks = NotePreviewBlock.blocks(of: body)
        let document = NoteSecretDocument(body: body)
        #expect(document.count == 4)
        // The preview draws each secret once, in source order, and keeps no separate list of them.
        #expect(drawnSecretIDs(blocks) == document.secrets.map(\.id))
        #expect(NotePreviewBlock.secretCount(in: blocks) == document.count)
        // A table row keeps its text around the secret, the secret at its cell.
        let rows = blocks.compactMap { block -> [NotePreviewBlock.Piece]? in
            guard case .line(let pieces, _, _) = block, pieces.first == .text("| db | ") else { return nil }
            return pieces
        }
        #expect(rows.count == 1)
        #expect(rows.first?.count == 3)
        #expect(rows.first?.last == .text(" |"))
        for block in blocks { #expect(!"\(block)".contains("table-secret")) }
    }

    @Test func aBodyWithoutSecretsDrawsNone() {
        #expect(NotePreviewBlock.secretCount(in: NotePreviewBlock.blocks(of: "Plain\n\n| a | b |")) == 0)
    }

    @Test func thePreviewCollapsesBlankLinesAndMarksCodeFences() {
        let blocks = NotePreviewBlock.blocks(of: "\n\nA\n\n\n\nB\n```\ncode\n```\n\n")
        #expect(
            blocks == [
                .line([.text("A")], heading: 0, isCode: false), .blank, .line([.text("B")], heading: 0, isCode: false),
                .line([.text("code")], heading: 0, isCode: true),
            ])
        #expect(NotePreviewBlock.blocks(of: "").isEmpty)
    }

    // MARK: Module

    func start(notes: [String]) async throws -> NotesModule {
        try temp.create()
        let storage = FakeStorage()
        storage.folder = temp.folder
        let context = FakeModuleContext(storage: storage, notesKey: FakeSyncedKeyStore(key: key))
        let module = NotesModule(
            makeStore: { folder, key, _ in
                NoteStore(folder: folder, key: key, io: NoteFileIO(deletion: .remove), watcher: nil)
            })
        try await module.start(context: context)
        for body in notes { _ = try await module.store?.create(body: body) }
        return module
    }

    @Test func theModuleHasNoClosedNotchPresenceAndTheTabIsReady() async throws {
        let module = try await start(notes: ["One\nbody ||\(secret)||"])
        #expect(module.state == .hidden)
        #expect(module.leftWingItems().isEmpty)
        #expect(module.compactView(size: .wide) == nil)
        #expect(module.tabContent == .ready)
        #expect(module.noteCount == 1)
        #expect(NotesList.rows(module.store?.notes ?? [], query: "").count == 1)
    }

    @Test func emptyStatesUseTheStatedCopy() {
        #expect(String(localizedEnglish: VigieCopy.noNotes.label) == "NO NOTES")
        #expect(String(localizedEnglish: VigieCopy.noMatch.label) == "NO MATCH")
        #expect(String(localizedEnglish: VigieCopy.noNotes.sentence ?? "") == "Press ⌥⌘N to write one.")
    }

    // MARK: Privacy

    @Test func privacyModeHidesTitleAndSummaryButNotTheCountOrEditTime() throws {
        let row = NotesListRow(note(sample[0].body))
        #expect(row.secretCount == 1)
        let theme = try ThemeLoader.loadBundled().resolve(themeID: "chrome-hologram", look: .dark).theme
        func image(_ privacy: Bool) -> Data? {
            let view = NotesListRowView(row: row, isSelected: false, select: {})
                .privacyActive(privacy)
                .vigieTheme(theme)
                .frame(width: 232, height: 60)
            return ImageRenderer(content: view).nsImage?.tiffRepresentation
        }
        let plain = image(false)
        let hidden = image(true)
        #expect(plain != nil && hidden != nil)
        #expect(plain != hidden)
    }
}
