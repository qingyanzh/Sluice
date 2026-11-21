import Foundation

/// What is left of the first subscription library (`subscriptions.library`, with profiles
/// referring to its entries as `Name = library`): only what the upgrade to the node library
/// needs to read it (`NodeLibraryMigration`). Nothing writes this file any more, and the
/// core refuses `Name = library` lines.
enum SubscriptionLibrary {
    static let fileName = "subscriptions.library"

    /// The library's entries; reference lines are skipped by `SubscriptionSource.all`.
    static func entries(in text: String) -> [SubscriptionSource] {
        SubscriptionSource.all(in: text, statuses: []).filter { !$0.isLegacy }
    }

    static func isReference(_ line: String) -> Bool {
        guard let eq = line.firstIndex(of: "=") else { return false }
        let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return value == "library" || value.hasPrefix("library,") || value.hasPrefix("library ,")
    }
}
