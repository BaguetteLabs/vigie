import AppKit
import Foundation
import SwiftUI
import Testing

@testable import VigieUI

/// French strings read straight from the String Catalogs in the repository, so a test can lay out French text
/// without changing the language of the machine that runs it.
enum FrenchCatalog {
    /// `Packages/`, found from this file.
    static let packages: URL = {
        var url = URL(fileURLWithPath: #filePath)
        while url.lastPathComponent != "Packages" && url.path != "/" { url.deleteLastPathComponent() }
        return url
    }()

    /// The `fr` value of `key` in the catalog at `path` under `Packages/` (`Modules/Time/Sources/Time`).
    static func value(_ key: String, in path: String = "VigieUI/Sources/VigieUI", _ arguments: any CVarArg...) -> String
    {
        let url = packages.appendingPathComponent(path).appendingPathComponent("Resources/Localizable.xcstrings")
        guard let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let strings = root["strings"] as? [String: Any],
            let entry = strings[key] as? [String: Any],
            let localizations = entry["localizations"] as? [String: Any],
            let fr = localizations["fr"] as? [String: Any],
            let unit = fr["stringUnit"] as? [String: Any],
            let text = unit["value"] as? String
        else { return "MISSING \(key)" }
        return arguments.isEmpty ? text : String(format: text, locale: Locale(identifier: "fr"), arguments: arguments)
    }

    /// Every `fr` string of a catalog, by key (plural variations excluded).
    static func all(in path: String) -> [String: String] {
        let url = packages.appendingPathComponent(path).appendingPathComponent("Resources/Localizable.xcstrings")
        guard let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let strings = root["strings"] as? [String: Any]
        else { return [:] }
        var result: [String: String] = [:]
        for (key, entry) in strings {
            guard let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any],
                let unit = (localizations["fr"] as? [String: Any])?["stringUnit"] as? [String: Any],
                let text = unit["value"] as? String
            else { continue }
            result[key] = text
        }
        return result
    }
}

/// Renders the tabs in French at the panel size (720 wide). Set `VIGIE_RENDER_DIR` to keep the PNGs; the
/// assertions are the width checks in `FrenchFitTests`.
@MainActor @Suite struct FrenchFitRenders {
    static let fr = Locale(identifier: "fr")
    static let timeModule = "Modules/Time/Sources/Time"

    static func render(_ view: some View, name: String, height: CGFloat = 350) throws {
        let theme = SessionsTabTests.theme(.dark)
        let framed =
            view
            .environment(\.locale, fr)
            .frame(width: 720, height: height)
            .background(theme.color(.surfacePanel))
            .vigieTheme(theme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        if let directory = ProcessInfo.processInfo.environment["VIGIE_RENDER_DIR"] {
            let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("fr-\(name).png"))
        }
    }

    @Test func sessions() throws {
        try L10n.$languageOverride.withValue("fr") {
            func label(_ key: String, _ minutes: Int) -> String {
                FrenchCatalog.value(
                    "status.withDetail", FrenchCatalog.value(key),
                    FrenchCatalog.value("status.elapsed.minutes").replacingOccurrences(of: "%lld", with: "\(minutes)"))
            }
            let rows = [
                SessionRowModel(
                    id: "a", glyphStatus: .blocked, agentName: "Claude Code", project: "vigie", lastAction: "Bash",
                    terminalName: "Ghostty", statusLabel: label("status.blocked", 12), accessibilityLabel: "a"),
                SessionRowModel(
                    id: "b", glyphStatus: .failed, agentName: "Claude Code", project: "infra-backup",
                    lastAction: "Connexion requise", terminalName: "Terminal",
                    statusLabel: label("status.failed", 41), canDismiss: true, accessibilityLabel: "b"),
                SessionRowModel(
                    id: "c", glyphStatus: .working, agentName: "Claude Code", project: "acme-billing",
                    lastAction: "Edit", terminalName: "Warp", statusLabel: label("status.working", 6),
                    accessibilityLabel: "c"),
                SessionRowModel(
                    id: "d", glyphStatus: .idle, agentName: "Claude Code", project: "dotfiles", lastAction: nil,
                    terminalName: "Warp", statusLabel: FrenchCatalog.value("status.idle"), accessibilityLabel: "d"),
            ]
            let snapshot = SessionsSnapshot(rows: rows)
            var tab = SessionsTabView(now: Date(), selection: "b", snapshot: { _ in snapshot }, onFocus: { _ in })
            tab.scrolls = false
            try Self.render(tab, name: "sessions")
        }
    }

    @Test func usage() throws {
        try L10n.$languageOverride.withValue("fr") {
            for (name, providers) in [
                ("main", [UsageTabTests.claude, UsageTabTests.codex]),
                ("overflow", [UsageTabTests.codex, UsageTabTests.ultra, UsageTabTests.gemini]),
            ] {
                var tab = UsageTabView(snapshot: { UsageTabSnapshot(providers: providers) }, onOpenSettings: {})
                tab.scrolls = false
                try Self.render(tab, name: "usage-\(name)", height: 420)
            }
        }
    }

    @Test func shelf() throws {
        try L10n.$languageOverride.withValue("fr") {
            let ids = ShelfTabTests.ids
            let rows = [
                ShelfRowModel(
                    id: ids[0], name: "build-log-2026-11-04.txt", kind: "TXT", sizeMode: "184 KO · RÉF.",
                    sourceApp: "Safari", addedTime: "14:31", addedDay: "AUJ.",
                    expiry: .timeLeft("6J RESTANTS", fraction: 1), accessibilityLabel: "a"),
                ShelfRowModel(
                    id: ids[2], name: "invoice-oct.pdf", kind: "PDF", sizeMode: "92 KO · COPIE", sourceApp: nil,
                    addedTime: "09:12", addedDay: "VEN. 30 OCT.",
                    expiry: .timeLeft("1J 18H RESTANTS", fraction: 0.25), accessibilityLabel: "b"),
                ShelfRowModel(
                    id: ids[3], name: "mock-usage-tab.png", kind: "PNG", sizeMode: "1,2 MO · ENREGISTRÉ",
                    sourceApp: nil, addedTime: "19:50", addedDay: "MER. 28 OCT.",
                    expiry: .expiring("EXPIRE DANS 5H", fraction: 0.03), accessibilityLabel: "c"),
                ShelfRowModel(
                    id: ids[4], name: "deploy-checklist.md", kind: "MD", sizeMode: "3 KO · RÉF.", sourceApp: nil,
                    addedTime: "10:05", addedDay: "LUN. 26 OCT.", expiry: .pinned, accessibilityLabel: "d"),
            ]
            let snapshot = ShelfTabSnapshot(
                title: "RÉSERVE · 4", expiringMeta: "1 BIENTÔT EXPIRÉ", ttlMeta: "TTL 7J", rows: rows,
                selectedID: ids[0], emptySentence: L10n.resource("shelf.empty.label"))
            var tab = ShelfTabView(hovered: ids[4], snapshot: { snapshot }, actions: ShelfTabActions())
            tab.interactive = false
            try Self.render(tab, name: "shelf", height: 420)
        }
    }

    @Test func time() throws {
        try L10n.$languageOverride.withValue("fr") {
            let value = { (key: String) in FrenchCatalog.value(key, in: Self.timeModule) }
            let rows = [
                TimeRowModel(
                    id: UUID(), label: "Thé", kind: FrenchCatalog.value("time.kind.timer", in: Self.timeModule, 5),
                    value: "3:06", subline: FrenchCatalog.value("time.subline.ends", in: Self.timeModule, "14:52"),
                    visual: .ring(fractionLeft: 0.6, paused: false), controls: [.pause, .reset, .remove],
                    accessibilityLabel: "a"),
                TimeRowModel(
                    id: UUID(), label: "Version 0.3",
                    kind: FrenchCatalog.value("time.kind.countdown", in: Self.timeModule, "SAM. 14 NOV.", "14:00"),
                    value: "7J 23H", subline: FrenchCatalog.value("time.subline.inHours", in: Self.timeModule, 191),
                    visual: .track(fractionElapsed: 0.1), controls: [.remove], accessibilityLabel: "b"),
                TimeRowModel(
                    id: UUID(), label: value("time.break.label"),
                    kind: FrenchCatalog.value("time.break.kind", in: Self.timeModule, 15), value: "15:00",
                    subline: value("time.break.subline.due"), visual: .breakDue,
                    controls: [.startBreak, .snooze, .skip], accessibilityLabel: "c"),
                TimeRowModel(
                    id: UUID(), label: "Pomodoro",
                    kind: FrenchCatalog.value("time.pomodoro.kind.away", in: Self.timeModule),
                    value: "12:00", subline: FrenchCatalog.value("time.subline.pausedAt", in: Self.timeModule, "14:30"),
                    visual: .ring(fractionLeft: 0.5, paused: true), controls: [.resume, .stop],
                    accessibilityLabel: "d"),
            ]
            let snapshot = TimeTabSnapshot(
                quickStart: TimeQuickStart(presets: [5, 10, 25], pomodoroLengths: "25 · 5 · 15"), rows: rows,
                runningCount: 4, canUndo: true)
            try Self.render(
                TimeTabView(snapshot: { snapshot }, actions: TimeTabActions()).rendering(minutes: ""), name: "time",
                height: 420)
        }
    }

    private static func zone(
        _ id: String, label: String, meta: String?, release: String, style: DropDisplayZone.Style = .standard,
        primary: Bool = false
    ) -> DropDisplayZone {
        DropDisplayZone(
            id: id, label: LocalizedStringResource(stringLiteral: label), glyph: "plus", accent: .iris2, style: style,
            isPrimary: primary, meta: meta.map { LocalizedStringResource(stringLiteral: $0) },
            releaseLine: LocalizedStringResource(stringLiteral: release), accessibilityLabel: "zone")
    }

    @Test func dropDisplayAndMiniZones() throws {
        let shelf = "Modules/Shelf/Sources/Shelf"
        let stash = Self.zone(
            "stash", label: FrenchCatalog.value("shelf.stash.label", in: shelf).uppercased(),
            meta: "CONSERVER 7 JOURS · 5 ÉLÉMENTS", release: FrenchCatalog.value("shelf.stash.release", in: shelf),
            primary: true)
        let ask = Self.zone(
            "ask", label: "DEMANDER À L'IA", meta: nil,
            release: FrenchCatalog.value(
                "agentsSessions.ask.release", in: "Modules/AgentsSessions/Sources/AgentsSessions"),
            style: .target)
        let airdrop = Self.zone(
            "airdrop", label: "AIRDROP", meta: FrenchCatalog.value("shelf.airdrop.meta", in: shelf),
            release: "RELÂCHER ET ENVOYER")
        let ocr = Self.zone(
            "ocr", label: FrenchCatalog.value("shelf.imageToText.label", in: shelf),
            meta: FrenchCatalog.value("shelf.imageToText.meta", in: shelf),
            release: "RELÂCHER ET COPIER")
        let theme = SessionsTabTests.theme(.dark)
        for hovered in ["stash", "ocr", "airdrop", "ask"] {
            let model = DropDisplayModel(
                layout: DropDisplayViewTests.full, zones: [stash, ask, airdrop, ocr], itemCount: 2,
                hoveredZoneID: hovered, hoveredAccepts: true)
            try Self.render(
                DropDisplayView(model: model, bandTheme: theme).frame(width: 700, height: 196), name: "drop-\(hovered)",
                height: 200)
        }
        let airdropMini = Self.zone(
            "airdrop", label: "AIRDROP", meta: FrenchCatalog.value("shelf.airdrop.miniMeta", in: shelf),
            release: "RELÂCHER ET ENVOYER")
        let ocrMini = Self.zone(
            "ocr", label: FrenchCatalog.value("shelf.imageToText.label", in: shelf),
            meta: FrenchCatalog.value("shelf.imageToText.miniMeta", in: shelf), release: "RELÂCHER ET COPIER")
        let minis = VStack(spacing: 8) {
            ForEach([airdropMini, ocrMini], id: \.id) { zone in
                DropMiniZone(zone: zone, phase: .hovered)
                DropMiniZone(zone: zone, phase: .idle)
            }
        }
        .frame(width: theme.componentLength("send-to-card", "width").map { $0 - 26 } ?? 186)
        try Self.render(minis, name: "mini-zones", height: 200)
    }

    @Test func peeks() throws {
        let core = "VigieCore/Sources/VigieCore"
        func action(_ key: String, _ shortcut: String) -> PeekAction {
            PeekAction(
                label: LocalizedStringResource(stringLiteral: FrenchCatalog.value(key, in: core)), shortcut: shortcut)
        }
        let theme = SessionsTabTests.theme(.dark)
        let margin = theme.peekShadow.margin
        let dwell = PeekDwellState(total: .seconds(5), remaining: .seconds(3), isRunning: false)
        let cases: [(String, PeekContent)] = [
            (
                "focus",
                PeekContent(
                    kind: .blocked, kicker: FrenchCatalog.value("peek.kicker.blocked", in: core),
                    title: "vigie / api-refactor", body: "Claude Code veut exécuter Bash · npm run db:migrate",
                    primary: action("peek.action.focusTerminal", PeekAction.primaryShortcut),
                    secondary: action("peek.action.dismiss", PeekAction.secondaryShortcut), accentRole: .statusBlocked)
            ),
            (
                "break",
                PeekContent(
                    kind: .breakDue, kicker: FrenchCatalog.value("peek.kicker.breakDue", in: core),
                    title: "C'est l'heure de la pause", body: "Concentré 52 min depuis 13:10",
                    primary: action("peek.action.startBreak", PeekAction.primaryShortcut),
                    secondary: action("peek.action.skip", PeekAction.secondaryShortcut), accentRole: .iris1,
                    tertiary: action("peek.action.snooze", PeekAction.tertiaryShortcut))
            ),
            (
                "usage",
                PeekContent(
                    kind: .quotaWarning, kicker: FrenchCatalog.value("peek.kicker.quotaWarning", in: core),
                    title: "Claude Code · 5H 84 %", body: "Réinitialisation à 16:40, dans 1H52",
                    primary: action("peek.action.openUsage", PeekAction.primaryShortcut),
                    secondary: action("peek.action.dismiss", PeekAction.secondaryShortcut), accentRole: .quotaWarning)
            ),
        ]
        for (name, content) in cases {
            let view = PeekView(content: content, dwell: dwell).padding(.horizontal, margin).padding(.bottom, margin)
            try Self.render(view, name: "peek-\(name)", height: 200)
        }
    }
}
