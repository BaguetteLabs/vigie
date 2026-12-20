import AppKit
import SwiftUI
import VigieUI

/// The name and version Settings › About shows, read from the app bundle's Info.plist.
struct AboutInfo: Equatable {
    var name: String
    var version: String?
    var build: String?

    /// - Parameter info: the bundle's info dictionary (`Bundle.main.infoDictionary`); missing keys fall back to `Vigie`.
    init(info: [String: Any]?) {
        func text(_ key: String) -> String? {
            guard let value = info?[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        name = text("CFBundleDisplayName") ?? text("CFBundleName") ?? "Vigie"
        version = text("CFBundleShortVersionString")
        build = text("CFBundleVersion")
    }

    /// `Version 0.1.0 (42)`, `Version 0.1.0` without a build number, nil without a version.
    var versionText: String? {
        guard let version else { return nil }
        guard let build, build != version else { return SettingsText.format("settings.about.version", version) }
        return SettingsText.format("settings.about.version.build", version, build)
    }
}

/// The Support section: drawn only while there is something to list.
struct AboutSponsorsSection: View {
    let controller: SettingsController
    let sponsors: [AboutLink]

    static func isVisible(_ sponsors: [AboutLink]) -> Bool { !sponsors.isEmpty }

    var body: some View {
        if Self.isVisible(sponsors) {
            Section {
                ForEach(sponsors) { AboutLinkRow(controller: controller, link: $0) }
            } header: {
                Text(SettingsText.resource("settings.about.section.support"))
            }
        }
    }
}

/// One tappable link: opens in the default browser through the controller's URL seam.
struct AboutLinkRow: View {
    let controller: SettingsController
    let link: AboutLink

    var body: some View {
        Button {
            controller.openLink(link.url)
        } label: {
            LabeledContent {
                Image(systemName: "arrow.up.forward")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } label: {
                Text(verbatim: Self.title(link))
            }
        }
        .buttonStyle(.link)
        .accessibilityLabel(Text(verbatim: Self.accessibilityLabel(link)))
    }

    static func title(_ link: AboutLink) -> String {
        switch link.title {
        case .catalog(let key): SettingsText.string(key)
        case .verbatim(let text): text
        }
    }

    static func accessibilityLabel(_ link: AboutLink) -> String {
        SettingsText.format("settings.about.link.accessibility", title(link))
    }
}

/// A component row: its name and license, opening its page.
struct AboutCreditRow: View {
    let controller: SettingsController
    let credit: AboutCredit

    var body: some View {
        Button {
            controller.openLink(credit.url)
        } label: {
            LabeledContent {
                Text(verbatim: credit.license).foregroundStyle(.secondary)
            } label: {
                Text(verbatim: credit.name)
            }
        }
        .buttonStyle(.link)
        .accessibilityLabel(
            Text(
                verbatim: SettingsText.format(
                    "settings.about.credit.accessibility", credit.name, credit.license)))
    }
}

/// Settings › About: identity, credits, links, the optional Support section and the log button.
struct AboutPaneContent: View {
    let controller: SettingsController
    var info = AboutInfo(info: Bundle.main.infoDictionary)
    /// Called when the icon is clicked (replays the start animation). Nil: the icon is plain, not a button.
    var onReplay: (() -> Void)?

    /// The Vigie mark, hidden from accessibility; a plain button when `onReplay` is set.
    @ViewBuilder var icon: some View {
        let mark = VigieMark(size: SettingsWindowMetrics.aboutIconSize).accessibilityHidden(true)
        if let onReplay {
            Button(action: onReplay) { mark }
                .buttonStyle(.plain)
        } else {
            mark
        }
    }

    var body: some View {
        Section {
            HStack(spacing: SettingsWindowMetrics.aboutHeaderSpacing) {
                icon
                VStack(alignment: .leading) {
                    Text(verbatim: info.name).font(.title2.bold())
                    if let version = info.versionText {
                        Text(verbatim: version)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text(SettingsText.resource("settings.about.tagline"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
        }
        Section {
            LabeledContent {
                Text(verbatim: AboutLinks.maker)
            } label: {
                Text(SettingsText.resource("settings.about.madeBy"))
            }
            AboutCreditRow(controller: controller, credit: AboutLinks.appLicense)
        } header: {
            Text(SettingsText.resource("settings.about.section.credits"))
        }
        Section {
            ForEach(AboutLinks.components) { AboutCreditRow(controller: controller, credit: $0) }
        } header: {
            Text(SettingsText.resource("settings.about.section.components"))
        }
        Section {
            ForEach(AboutLinks.links) { AboutLinkRow(controller: controller, link: $0) }
        } header: {
            Text(SettingsText.resource("settings.about.section.links"))
        }
        AboutSponsorsSection(controller: controller, sponsors: AboutLinks.sponsors)
        Section {
            LabeledContent {
                Button {
                    controller.openLog()
                } label: {
                    Text(SettingsText.resource("settings.about.log.open"))
                }
            } label: {
                Text(SettingsText.resource("settings.about.log.title"))
                Text(SettingsText.resource("settings.about.log.help"))
            }
        }
    }
}
