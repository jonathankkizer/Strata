import Foundation

/// The words for how many items a folder has.
enum BrowseStatus {
    static func text(count: Int, selected: Int, isLoading: Bool) -> String {
        if isLoading { return count == 0 ? String(localized: "Loading\u{2026}") : String(localized: "\(count) so far\u{2026}") }
        if selected > 0 { return String(localized: "\(selected) of \(count) selected") }
        return count == 1 ? String(localized: "1 item") : String(localized: "\(count) items")
    }
}
