import AppKit
import Foundation
import ModuleKit
import SwiftUI
import Testing

@testable import VigieCore

/// Settings › About and the activity log window.
@MainActor @Suite(.serialized) struct AboutPaneTests {
    @Test func aboutIsTheLastPaneWithTheInfoSymbol() async throws {
        let h = try await SettingsHarness()
        let last = try #require(h.controller.panes.last)
        #expect(last.id == "about")
        #expect(last.icon == "info.circle")
        #expect(String(localizedEnglish: last.title) == "About")
        #expect(SettingsPaneCatalog.corePaneIDs.last == "about")
        #expect(h.controller.resolvePane("about") == "about")
        await h.tearDown()
    }

    @Test func aboutPaneRendersWithAndWithoutAReplayButton() async throws {
        let h = try await SettingsHarness()
        for replay in [nil, { () -> Void in }] as [(() -> Void)?] {
            var view = AboutPaneContent(controller: h.controller)
            view.onReplay = replay
            // Form content does not render through ImageRenderer, so the header row is drawn on its own.
            let row = HStack(spacing: SettingsWindowMetrics.aboutHeaderSpacing) {
                view.icon
                VStack(alignment: .leading) {
                    Text(verbatim: "Vigie").font(.title2.bold())
                    Text(verbatim: "Version 0.1.0 (1)").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(20).background(Color(nsColor: .windowBackgroundColor))
            let renderer = ImageRenderer(content: row)
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            #expect(CGFloat(image.height) >= SettingsWindowMetrics.aboutIconSize * 2)
            if let directory = ProcessInfo.processInfo.environment["VIGIE_RENDER_DIR"] {
                let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("about-\(replay == nil).png"))
            }
        }
        await h.tearDown()
    }

    @Test func versionTextFormatsVersionAndBuild() {
        let full = AboutInfo(info: [
            "CFBundleDisplayName": "Vigie Dev", "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "42",
        ])
        #expect(full.name == "Vigie Dev")
        #expect(full.versionText == "Version 0.1.0 (42)")
        let sameBuild = AboutInfo(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "1.2"])
        #expect(sameBuild.versionText == "Version 1.2")
        let noBuild = AboutInfo(info: ["CFBundleName": "Vigie", "CFBundleShortVersionString": "1.2"])
        #expect(noBuild.name == "Vigie")
        #expect(noBuild.versionText == "Version 1.2")
        let empty = AboutInfo(info: nil)
        #expect(empty.name == "Vigie")
        #expect(empty.versionText == nil)
    }

    @Test func everyLinkIsAnHTTPSURLWithAUniqueID() {
        let all = AboutLinks.links + AboutLinks.sponsors
        #expect(all.count == Set(all.map(\.id)).count)
        for url in all.map(\.url) + (AboutLinks.components + [AboutLinks.appLicense]).map(\.url) {
            #expect(url.scheme == "https", "\(url)")
            #expect(url.host?.isEmpty == false, "\(url)")
        }
        #expect(AboutLinks.links.map(\.id) == ["website", "github", "issues"])
        #expect(AboutLinks.website.url.absoluteString == "https://baguette-labs.fr/")
        #expect(AboutLinks.github.url.absoluteString == "https://github.com/BaguetteLabs/vigie")
    }

    @Test func creditsListTheAllowlistAndTheAppLicense() {
        #expect(
            AboutLinks.components.map(\.name)
                == ["Sparkle", "GRDB.swift", "KeyboardShortcuts", "swift-toml", "Yams", "swift-markdown"])
        for credit in AboutLinks.components { #expect(!credit.license.isEmpty) }
        #expect(
            AboutLinks.components.map(\.license) == Array(repeating: "MIT", count: 5) + [
                "Apache-2.0 WITH Swift-exception"
            ])
        #expect(AboutLinks.appLicense.license == "GPL-3.0-only")
        #expect(AboutLinks.maker == "Baguette Labs")
    }

    @Test func sponsorSectionIsHiddenWhenEmptyAndShownOtherwise() {
        #expect(AboutLinks.sponsors.isEmpty)
        #expect(!AboutSponsorsSection.isVisible(AboutLinks.sponsors))
        let sponsor = AboutLink(
            id: "sponsor", title: .verbatim("Sponsor"), url: URL(string: "https://example.com/sponsor")!)
        #expect(AboutSponsorsSection.isVisible([sponsor]))
    }

    @Test func linkTitlesComeFromTheCatalogAndHaveAnAccessibilityLabel() {
        for link in AboutLinks.links {
            guard case .catalog(let key) = link.title else {
                Issue.record("\(link.id) must use a catalog key")
                continue
            }
            #expect(SettingsText.string(key) != key, "\(key)")
            #expect(AboutLinkRow.accessibilityLabel(link).hasSuffix(", opens in your browser"))
        }
        let verbatim = AboutLink(id: "x", title: .verbatim("Someone"), url: URL(string: "https://example.com")!)
        #expect(AboutLinkRow.accessibilityLabel(verbatim) == "Someone, opens in your browser")
        let keys = [
            "settings.pane.about", "settings.about.version", "settings.about.version.build", "settings.about.tagline",
            "settings.about.section.credits", "settings.about.section.components", "settings.about.section.links",
            "settings.about.section.support", "settings.about.madeBy", "settings.about.link.accessibility",
            "settings.about.credit.accessibility", "settings.about.log.title", "settings.about.log.help",
            "settings.about.log.open", "settings.log.window.title",
        ]
        for key in keys { #expect(SettingsText.string(key) != key, "\(key)") }
    }

    @Test func linksOpenThroughTheURLSeam() async throws {
        let h = try await SettingsHarness()
        var opened: [URL] = []
        h.controller.openURL = { opened.append($0) }
        h.controller.openLink(AboutLinks.github.url)
        #expect(opened == [AboutLinks.github.url])
        await h.tearDown()
    }

    @Test func generalNoLongerHoldsTheLogSection() async throws {
        let h = try await SettingsHarness()
        guard case .core(let sections)? = h.controller.pane("general")?.content else {
            Issue.record("general is a core pane")
            return
        }
        // The log has no config keys: General's sections stay the generated rows, and the log view is drawn only
        // by the About pane and the log window.
        #expect(sections.allSatisfy { !$0.keys.isEmpty })
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/VigieCore/Settings/SettingsViews.swift"), encoding: .utf8)
        #expect(!source.contains("ActivityPaneView"))
        await h.tearDown()
    }

    @Test func theLogWindowIsSingleAndReused() async throws {
        let h = try await SettingsHarness()
        let controller = LogWindowController(model: h.controller.activity, autosaveName: nil)
        var activations = 0
        controller.activateApp = { activations += 1 }
        #expect(controller.window == nil)
        controller.open()
        let first = try #require(controller.window)
        #expect(controller.isOpen)
        #expect(String(first.title) == "Activity log")
        controller.open()
        #expect(controller.window === first)
        #expect(activations == 2)
        first.close()
        #expect(!controller.isOpen)
        controller.open()
        #expect(controller.window === first)
        #expect(controller.isOpen)
        first.close()
        await h.tearDown()
    }

    @Test func openLogOpensTheControllersWindow() async throws {
        let h = try await SettingsHarness()
        h.controller.logWindow.activateApp = {}
        h.controller.openLog()
        #expect(h.controller.logWindow.isOpen)
        h.controller.logWindow.window?.close()
        await h.tearDown()
    }
}
