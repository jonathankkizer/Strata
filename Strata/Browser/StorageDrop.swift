import AppKit

/// What's being dragged over a browse view, whichever kind it is.
@MainActor
final class StorageDrop {

    static let types: [NSPasteboard.PasteboardType] = [.fileURL, .strataObject]

    /// Reading a drag means decoding every item in it, and it's asked about on every
    /// movement of the mouse. The number is the drag's own.
    private var read: (sequence: Int, objects: [ObjectDrag])?

    func objects(in info: any NSDraggingInfo) -> [ObjectDrag] {
        guard ObjectDrag.isOn(info.draggingPasteboard) else { return [] }
        if let read, read.sequence == info.draggingSequenceNumber { return read.objects }
        let objects = ObjectDrag.read(from: info.draggingPasteboard)
        read = (info.draggingSequenceNumber, objects)
        return objects
    }

    static func files(in info: any NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    static func hasFiles(_ info: any NSDraggingInfo) -> Bool {
        info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    /// Whether this can be dropped at `location`.
    func isAccepted(_ info: any NSDraggingInfo, at location: BrowserLocation, account: ProviderAccount?) -> Bool {
        if Self.hasFiles(info) { return true }
        guard let account else { return false }
        return ObjectDrag.canDrop(objects(in: info), at: location, in: account)
    }
}
