import Foundation
@_spi(Host) import ModuleKit
import Testing
import VigieUI

@testable import Notes

/// Story 15.4: secret syntax, masking and copy.
@MainActor @Suite struct NoteSecretsTests {
    // MARK: Syntax

    @Test func anInlineSecretIsFoundWithItsExactValue() {
        let document = NoteSecretDocument(body: "Staging\npassword ||k7#Qe9!_v*Lm2x\\|| and more")
        #expect(document.count == 1)
        let secret = document.secrets[0]
        #expect(secret.kind == .inline)
        #expect(secret.value == "k7#Qe9!_v*Lm2x\\")
        #expect(secret.leadingText == "password")
        #expect(document.textWithoutSecrets == "Staging\npassword  and more")
    }

    @Test func aSecretBlockIsFoundWithItsLines() {
        let body = "Env\n\n```secret\nDB_PASS=abc\nAPI_KEY=def\n```\n\nafter"
        let document = NoteSecretDocument(body: body)
        #expect(document.count == 1)
        #expect(document.secrets[0].kind == .block)
        #expect(document.secrets[0].value == "DB_PASS=abc\nAPI_KEY=def")
        #expect(document.secrets[0].lineCount == 2)
        #expect(!document.textWithoutSecrets.contains("abc"))
        #expect(document.textWithoutSecrets.contains("after"))
    }

    @Test func aLabelNeverHoldsAnEarlierSecretOnTheSameLine() {
        let document = NoteSecretDocument(body: "user ||first-value|| pass ||second-value||")
        #expect(document.secrets.map(\.leadingText) == ["user", "user  pass"])
    }

    @Test func secretsAreListedInSourceOrder() {
        let document = NoteSecretDocument(body: "a ||one||\n\n```secret\ntwo\n```\n\nb ||three||")
        #expect(document.secrets.map(\.kind) == [.inline, .block, .inline])
        #expect(document.secrets.map(\.id) == [0, 1, 2])
        #expect(document.secrets.map(\.value) == ["one", "two", "three"])
    }

    @Test func barsInCodeAreNotSecrets() {
        let body = "inline `a ||no|| b`\n\n```swift\nlet x = a || b || c\n```"
        #expect(NoteSecretDocument(body: body).count == 0)
    }

    @Test func aSecretInATableCellIsFoundAndMaskedInTheSummary() {
        let body = "Title\n\n| user | password |\n|---|---|\n| root | ||hunter2*_#|| |\n"
        let document = NoteSecretDocument(body: body)
        #expect(document.secrets.map(\.value) == ["hunter2*_#"])
        #expect(!document.textWithoutSecrets.contains("hunter2"))
        let line = NoteSummary.line(of: body)
        #expect(!line.contains("hunter2"))
        #expect(line.contains("| root |"))
        #expect(NoteSummary.secretCount(in: body) == 1)
    }

    @Test func anEmptyCellBarIsNotASecret() {
        #expect(NoteSecretDocument(body: "| a || b |\n|---|---|\n| c || d |\n").count == 0)
        #expect(NoteSecretDocument(body: "| a ||  || b |\n|---|---|---|\n| c |||| d |\n").count == 0)
    }

    @Test func twoSecretsInTwoTableCells() {
        let body = "| a | b |\n|---|---|\n| ||one|| | ||two|| |\n"
        let document = NoteSecretDocument(body: body)
        #expect(document.secrets.map(\.value) == ["one", "two"])
        #expect(document.secrets.map(\.leadingText) == ["|", "|  |"])
        #expect(!NoteSummary.line(of: "T\n" + body).contains("one"))
    }

    @Test func aTableSecretNeverCrossesCells() {
        #expect(NoteSecretDocument(body: "| a || b | c || d |\n|---|---|---|---|---|---|\n").count == 0)
        #expect(NoteSecretDocument(body: "| a | `||x||` |\n|---|---|\n").count == 0)
    }

    @Test func aSecretFenceMayCarryWordsAfterTheLanguage() {
        let document = NoteSecretDocument(body: "```secret prod\nhunter2\n```")
        #expect(document.secrets.map(\.value) == ["hunter2"])
        #expect(!NoteSummary.line(of: "Title\n```secret prod\nhunter2\n```").contains("hunter2"))
    }

    @Test func otherFencedBlocksAreNotSecrets() {
        let document = NoteSecretDocument(body: "```text\nplain\n```")
        #expect(document.count == 0)
    }

    @Test func emptyAndUnclosedBarsAreNotSecrets() {
        #expect(NoteSecretDocument(body: "a |||| b").count == 0)
        #expect(NoteSecretDocument(body: "a ||   || b").count == 0)
        #expect(NoteSecretDocument(body: "a ||open\nclose|| b").count == 0)
        #expect(NoteSecretDocument(body: "a ||open").count == 0)
    }

    @Test func aSecretIsNeverShownByDescriptionOrMirror() {
        let secret = NoteSecretDocument(body: "||hunter2-value||").secrets[0]
        for text in [
            secret.description, secret.debugDescription, String(describing: secret), String(reflecting: secret),
            "\(Mirror(reflecting: secret).children.map { "\($0.value)" })",
        ] {
            #expect(!text.contains("hunter2"))
        }
    }

    // MARK: Summaries

    @Test func aSummaryShowsOnlyTheSecretCount() {
        let body = "Staging DB\nhost staging-db.internal ||p4ss-word|| user\n\n```secret\nTOKEN-123\n```"
        let line = NoteSummary.line(of: body)
        #expect(!line.contains("p4ss"))
        #expect(!line.contains("TOKEN"))
        #expect(line.contains("host staging-db.internal"))
        #expect(line.hasSuffix("2 SECRETS"))
        #expect(NoteSummary.secretCount(in: body) == 2)
        #expect(NoteSummary.line(of: "T\n||x||").hasSuffix("1 SECRET"))
        #expect(NoteSummary.line(of: "Title\njust text") == "just text")
    }

    // MARK: Reveal

    @Test func clickingTogglesRevealAndAChangeOfSecretsMasksAgain() {
        let state = SecretRevealState()
        let first = NoteSecretDocument(body: "||a|| ||b||").secrets
        state.update(secrets: first)
        state.toggle(first[0], privacyActive: false)
        #expect(state.isRevealed(first[0], privacyActive: false))
        #expect(!state.isRevealed(first[1], privacyActive: false))
        state.toggle(first[0], privacyActive: false)
        #expect(!state.isRevealed(first[0], privacyActive: false))
        state.toggle(first[1], privacyActive: false)
        state.update(secrets: first)  // unchanged: kept
        #expect(state.isRevealed(first[1], privacyActive: false))
        state.update(secrets: NoteSecretDocument(body: "||a|| ||c||").secrets)
        #expect(state.revealed.isEmpty)
    }

    @Test func privacyModeMakesRevealUnavailable() {
        let state = SecretRevealState()
        let secrets = NoteSecretDocument(body: "||a||").secrets
        state.update(secrets: secrets)
        state.toggle(secrets[0], privacyActive: true)
        #expect(state.revealed.isEmpty)
        state.toggle(secrets[0], privacyActive: false)
        #expect(state.isRevealed(secrets[0], privacyActive: false))
        // Privacy turned on afterwards: shown masked again.
        #expect(!state.isRevealed(secrets[0], privacyActive: true))
    }

    @Test func aRevealDoesNotComeBackWhenPrivacyModeEnds() {
        let state = SecretRevealState()
        let secrets = NoteSecretDocument(body: "||a||").secrets
        state.update(secrets: secrets)
        state.toggle(secrets[0], privacyActive: false)
        state.privacyChanged(active: true)
        state.privacyChanged(active: false)
        #expect(!state.isRevealed(secrets[0], privacyActive: false))
    }

    @Test func theMasksHaveAFixedWidth() {
        #expect(SecretMask.inline.count == 10)
        #expect(SecretMask.blockLine.count == 36)
    }

    // MARK: Copy

    @Test func theDrainLineAndCountdownFollowTheDelay() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let copy = SecretCopy(fingerprint: 1, startedAt: start, duration: .seconds(30))
        #expect(copy.remaining(at: start) == 30)
        #expect(copy.fraction(at: start) == 1)
        #expect(abs(copy.fraction(at: start.addingTimeInterval(15)) - 0.5) < 0.0001)
        #expect(copy.remaining(at: start.addingTimeInterval(40)) == 0)
        #expect(copy.fraction(at: start.addingTimeInterval(40)) == 0)
    }
}

/// Story 15.4: copying through the module.
@MainActor @Suite struct NotesSecretCopyTests {
    let temp = TempNotes()
    let key = SyncedKey.random()
    let opened = Date(timeIntervalSince1970: 1_800_000_000)

    func start(
        settings: [String: any SettingValue] = [:], sleep: @escaping @Sendable (Duration) async throws -> Void
    ) async throws -> (NotesModule, FakeModuleContext) {
        try temp.create()
        let storage = FakeStorage()
        storage.folder = temp.folder
        let context = FakeModuleContext(
            settings: settings, storage: storage, notesKey: FakeSyncedKeyStore(key: key))
        let opened = opened
        let module = NotesModule(
            makeStore: { folder, key, _ in
                NoteStore(folder: folder, key: key, io: NoteFileIO(deletion: .remove), watcher: nil, now: { opened })
            },
            now: { opened }, clipboardSleep: sleep)
        try await module.start(context: context)
        return (module, context)
    }

    @Test func copyingATableSecretFromTheTabSetsTheSharedCopyStateForTheFooter() async throws {
        let (module, context) = try await start(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        let secret = NoteSecretDocument(body: "| user | pass |\n|---|---|\n| root | ||k7-value|| |\n").secrets[0]
        module.copySecret(secret)
        #expect(context.fakeClipboard.copies.first?.text == "k7-value")
        let copy = try #require(module.secretCopy)
        #expect(copy.isCopy(of: secret))
        #expect(copy.remaining(at: opened) == 30)
        #expect(String(localized: NotesText.copiedClears(seconds: 30)).uppercased() == "COPIED · CLEARS IN 30S")
        await module.stop()
    }

    @Test func copyPutsThePlainValueOnTheClipboardWithTheClearDelay() async throws {
        let (module, context) = try await start(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        let secret = NoteSecretDocument(body: "password ||k7-value||").secrets[0]
        module.copySecret(secret)
        let copies = context.fakeClipboard.copies
        #expect(copies.count == 1)
        #expect(copies.first?.text == "k7-value")
        #expect(copies.first?.clearAfter == .seconds(30))
        #expect(module.secretCopy?.isCopy(of: secret) == true)
        #expect(module.secretCopy?.duration == .seconds(30))
        await module.stop()
        #expect(module.secretCopy == nil)
    }

    @Test func theClearDelayComesFromTheSetting() async throws {
        let (module, context) = try await start(
            settings: ["clipboard_clear": Duration.seconds(10)], sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        module.copySecret(NoteSecretDocument(body: "||x||").secrets[0])
        #expect(context.fakeClipboard.copies.first?.clearAfter == .seconds(10))
        await module.stop()
    }

    @Test func aBlockIsCopiedWhole() async throws {
        let (module, context) = try await start(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        module.copySecret(NoteSecretDocument(body: "```secret\nA=1\nB=2\n```").secrets[0])
        #expect(context.fakeClipboard.copies.first?.text == "A=1\nB=2")
        await module.stop()
    }

    @Test func theFooterStateEndsWhenTheDelayPasses() async throws {
        let gate = ManualSleeper()
        let (module, _) = try await start(sleep: { try await gate.sleep($0) })
        module.copySecret(NoteSecretDocument(body: "||x||").secrets[0])
        #expect(module.secretCopy != nil)
        for _ in 0..<500 where gate.pending == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        gate.release()
        for _ in 0..<500 where module.secretCopy != nil { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(module.secretCopy == nil)
        await module.stop()
    }

    @Test func aSecondCopyReplacesTheFirstAndKeepsItsOwnCountdown() async throws {
        let (module, context) = try await start(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        let secrets = NoteSecretDocument(body: "||one|| ||two||").secrets
        module.copySecret(secrets[0])
        module.copySecret(secrets[1])
        #expect(module.secretCopy?.isCopy(of: secrets[1]) == true)
        #expect(module.secretCopy?.isCopy(of: secrets[0]) == false)
        #expect(context.fakeClipboard.copies.map(\.text) == ["one", "two"])
        await module.stop()
    }

    @Test func thePanelSessionTracksItsDraftSecrets() async throws {
        let session = NotesPanelSession(store: nil, now: opened, isSynced: false)
        #expect(session.secretDocument.count == 0)
        session.draft = "T\n||s1|| ```x```"
        #expect(session.secretDocument.count == 1)
        session.reveals.toggle(session.secretDocument.secrets[0], privacyActive: false)
        session.draft = "T\n||s2||"
        #expect(session.reveals.revealed.isEmpty)
        await session.close()
    }
}
