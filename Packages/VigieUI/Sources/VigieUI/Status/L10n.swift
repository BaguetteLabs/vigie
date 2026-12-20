import Foundation

/// Lookups in the VigieUI String Catalog (AD-15). Keys are dynamic here, so this goes through `Bundle`.
enum L10n {
    /// A language that replaces the process language for one task, so a test renders a view in French without
    /// changing the machine's language (task-scoped: parallel tests do not see each other's value).
    @TaskLocal static var languageOverride: String?

    /// The bundle that answers lookups: the module bundle, or its `.lproj` of the overriding language.
    private static var bundle: Bundle {
        guard let code = languageOverride,
            let path = Bundle.module.path(forResource: code, ofType: "lproj"),
            let localized = Bundle(path: path)
        else { return Bundle.module }
        return localized
    }

    /// The localized value for `key`, or `key` itself when the catalog has no entry.
    static func string(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    /// A catalog value used as a `String(format:)` pattern (`%@`, `%lld`, positional `%1$@`).
    static func format(_ key: String, _ arguments: any CVarArg...) -> String {
        String(format: string(key), locale: catalogLocale, arguments: arguments)
    }

    /// A catalog entry as a resource, so views and callers resolve it in their own locale.
    static func resource(_ key: String) -> LocalizedStringResource {
        var resource = LocalizedStringResource(String.LocalizationValue(key), bundle: .atURL(Bundle.module.bundleURL))
        if let code = languageOverride { resource.locale = Locale(identifier: code) }
        return resource
    }

    /// The locale the catalog strings resolve in (its first preferred localization), so numbers and
    /// durations formatted next to catalog words use the same language.
    static var catalogLocale: Locale {
        Locale(identifier: languageOverride ?? Bundle.module.preferredLocalizations.first ?? "en")
    }
}
