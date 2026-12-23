import Foundation

/// The words for how many items a folder has.
enum BrowseStatus {
    static func text(count: Int, selected: Int, isLoading: Bool) -> String {
        let number = count.formatted()
        if isLoading { return count == 0 ? "Loading\u{2026}" : "\(number) so far\u{2026}" }
        if selected > 0 { return "\(selected.formatted()) of \(number) selected" }
        return count == 1 ? "1 item" : "\(number) items"
    }
}
