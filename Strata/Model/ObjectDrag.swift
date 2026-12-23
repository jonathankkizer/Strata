import AppKit

extension NSPasteboard.PasteboardType {
    /// An object or folder inside Strata, dragged or copied from one place in storage to
    /// another. Private to the app: other apps take the file promise beside it.
    static let strataObject = NSPasteboard.PasteboardType("com.kizersolutions.strata.object")
}

/// One object or folder on the pasteboard, and which account it's in. A selection is one
/// pasteboard item apiece.
struct ObjectDrag: Codable, Sendable, Equatable {
    var account: ProviderAccount
    var container: String
    var key: String
    var size: Int64
    var isPrefix: Bool
    var contentType: String?

    init(account: ProviderAccount, container: String, object: StorageObject) {
        self.account = account
        self.container = container
        key = object.key
        size = object.size
        isPrefix = object.isPrefix
        contentType = object.contentType
    }

    var object: StorageObject {
        StorageObject(key: key, size: size, contentType: contentType, isPrefix: isPrefix)
    }

    var data: Data? { try? JSONEncoder().encode(self) }

    static func read(from pasteboard: NSPasteboard) -> [ObjectDrag] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            item.data(forType: .strataObject).flatMap { try? JSONDecoder().decode(ObjectDrag.self, from: $0) }
        }
    }

    /// Whether there are any, without decoding them all: asked on every mouse move of a drag.
    static func isOn(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.strataObject]) != nil
    }

    /// Whether dropping these at `location` would put something back where it already is,
    /// or a folder inside itself. The Finder refuses both.
    static func canDrop(_ drags: [ObjectDrag], at location: BrowserLocation, in account: ProviderAccount) -> Bool {
        !drags.isEmpty && drags.allSatisfy { drag in
            guard drag.account == account, drag.container == location.container else { return true }
            if CopyPlanning.parent(of: drag.key) == location.prefix { return false }
            return !(drag.isPrefix && location.prefix.hasPrefix(drag.key))
        }
    }
}
