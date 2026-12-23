import AppKit
import Testing
@testable import Strata

@MainActor
@Suite("Transfer rows")
struct TransferRowTests {
    @Test("The icon and button stay put, whatever the name's length or kind of transfer")
    func alignment() {
        let store = MemoryProvider(["one": [:]], kind: .azureBlob), one = StorageContainer(name: "one")
        let long = String(repeating: "a_very_long_name_", count: 10)
        let copier = ObjectCopier(sourceKey: "a", sourceContainer: one, source: store, key: long, container: one, destination: store, replacesExisting: false, removesOriginal: true)
        let items = [
            TransferItem(downloadKey: "a", container: one, to: URL(filePath: "/tmp/a"), byteCount: 0, contentType: nil, provider: store),
            TransferItem(copier: copier, byteCount: 7000, contentType: nil, destination: long + "/" + long),
        ]
        for state in [TransferState.completed, .running, .failed(long)] {
            for item in items {
                item.state = state
                let row = TransferRowView(frame: NSRect(x: 0, y: 0, width: 380, height: 66))
                row.update(with: item)
                row.layoutSubtreeIfNeeded()
                #expect(row.icon.frame.minX == TransferRowView.margin && row.icon.frame.width == 20)
                #expect(row.actionButton.frame.maxX == 380 - TransferRowView.margin)
                let name = row.nameField.convert(row.nameField.bounds, to: row)
                #expect(abs(name.minX - (row.icon.frame.maxX + 8)) <= 4 && name.maxX <= row.actionButton.frame.minX)
            }
        }
    }
}
