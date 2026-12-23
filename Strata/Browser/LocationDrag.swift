import AppKit

extension NSPasteboard.PasteboardType {
    /// A place inside Strata, dragged to the Favorites section. Private to the app; other
    /// apps take the file promise a folder also carries.
    static let strataLocation = NSPasteboard.PasteboardType("com.kizersolutions.strata.location")
}

/// The payload behind a location drag: which place, and — when the drag started from
/// an existing favorite — which favorite, so a drop inside the Favorites section
/// reorders instead of adding a duplicate.
struct LocationDrag: Codable, Sendable, Equatable {
    var account: ProviderAccount
    var container: String
    var prefix: String
    var favoriteID: UUID?

    init(account: ProviderAccount, location: BrowserLocation, favoriteID: UUID? = nil) {
        self.account = account
        self.container = location.container
        self.prefix = location.prefix
        self.favoriteID = favoriteID
    }

    var location: BrowserLocation {
        BrowserLocation(container: container, prefix: prefix)
    }

    // MARK: - Pasteboard

    /// A pasteboard item carrying just this drag, as a favorite in the sidebar does.
    func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        write(to: item)
        return item
    }

    func write(to item: NSPasteboardItem) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        item.setData(data, forType: .strataLocation)
    }

    /// Reads the first location drag on a pasteboard, if there is one.
    static func read(from pasteboard: NSPasteboard) -> LocationDrag? {
        guard let data = pasteboard.data(forType: .strataLocation) else { return nil }
        return try? JSONDecoder().decode(LocationDrag.self, from: data)
    }
}
