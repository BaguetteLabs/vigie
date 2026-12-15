import Foundation

extension String {
    /// Resolves a catalog resource in English, so assertions on UI text do not depend on the language of the
    /// machine running the tests (the catalogs also carry French).
    init(localizedEnglish resource: LocalizedStringResource) {
        var pinned = resource
        pinned.locale = Locale(identifier: "en")
        self = String(localized: pinned)
    }
}
