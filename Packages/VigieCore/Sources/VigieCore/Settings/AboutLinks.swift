import Foundation

/// One link row of Settings › About.
public struct AboutLink: Identifiable, Sendable, Equatable {
    /// What the row reads: a String Catalog key of the VigieCore catalog, or a name that is never translated
    /// (a sponsor, a person, a project).
    public enum Title: Sendable, Equatable {
        case catalog(String)
        case verbatim(String)
    }

    public let id: String
    public let title: Title
    public let url: URL

    public init(id: String, title: Title, url: URL) {
        self.id = id
        self.title = title
        self.url = url
    }
}

/// An open-source component Vigie ships, with its license (AD-16 allowlist).
public struct AboutCredit: Identifiable, Sendable, Equatable {
    public let name: String
    /// SPDX identifier, shown as written.
    public let license: String
    public let url: URL

    public var id: String { name }
}

/// Every URL and credit that Settings › About shows. This is the one place to edit them.
public enum AboutLinks {
    /// The maker named in the credits.
    public static let maker = "Baguette Labs"

    /// PLACEHOLDER: the Baguette Labs website is not documented anywhere in the repo (docs, Info.plist, Sparkle
    /// feed). This is the organization page on GitHub until the real address is confirmed.
    public static let website = AboutLink(
        id: "website", title: .catalog("settings.about.link.website"),
        url: URL(string: "https://github.com/BaguetteLabs")!)

    public static let github = AboutLink(
        id: "github", title: .catalog("settings.about.link.github"),
        url: URL(string: "https://github.com/BaguetteLabs/vigie")!)

    public static let issues = AboutLink(
        id: "issues", title: .catalog("settings.about.link.issues"),
        url: URL(string: "https://github.com/BaguetteLabs/vigie/issues")!)

    /// The Links section, in display order.
    public static let links: [AboutLink] = [website, github, issues]

    /// The Support section. EMPTY on purpose: the section stays hidden while this list is empty. To add a sponsor
    /// link, append an `AboutLink` here (`.verbatim` title for a name, `.catalog` for a translated one).
    public static let sponsors: [AboutLink] = []

    /// Vigie's own license (GPL-3.0-only).
    public static let appLicense = AboutCredit(
        name: "Vigie", license: "GPL-3.0-only",
        url: URL(string: "https://github.com/BaguetteLabs/vigie/blob/master/LICENSE")!)

    /// The open-source components of the AD-16 allowlist, with the license each one ships under.
    public static let components: [AboutCredit] = [
        AboutCredit(
            name: "Sparkle", license: "MIT", url: URL(string: "https://github.com/sparkle-project/Sparkle")!),
        AboutCredit(name: "GRDB.swift", license: "MIT", url: URL(string: "https://github.com/groue/GRDB.swift")!),
        AboutCredit(
            name: "KeyboardShortcuts", license: "MIT",
            url: URL(string: "https://github.com/sindresorhus/KeyboardShortcuts")!),
        AboutCredit(name: "swift-toml", license: "MIT", url: URL(string: "https://github.com/mattt/swift-toml")!),
        AboutCredit(name: "Yams", license: "MIT", url: URL(string: "https://github.com/jpsim/Yams")!),
        AboutCredit(
            name: "swift-markdown", license: "Apache-2.0",
            url: URL(string: "https://github.com/swiftlang/swift-markdown")!),
    ]
}
