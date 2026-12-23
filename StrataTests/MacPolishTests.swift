import Testing
import AppKit
@testable import Strata

@Suite("Transfer rate")
struct TransferRateTests {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    @Test("Speed and time left, once there's enough to go on")
    func steady() {
        var rate = TransferRate()
        rate.record(0, at: start)
        rate.record(1_000_000, at: start + 1)
        #expect(rate.summary(remaining: 1, at: start + 1) == nil)
        for second in 2...10 { rate.record(Int64(second) * 1_000_000, at: start + Double(second)) }
        #expect(rate.bytesPerSecond(at: start + 10) == 1_000_000)
        #expect(rate.summary(remaining: 120_000_000, at: start + 10) == "1 MB/s, about 2 minutes left")
    }

    @Test("A transfer that has slowed down says so, and one that has stalled slows to nothing")
    func followsTheConnection() {
        var rate = TransferRate()
        for second in 0...10 { rate.record(Int64(second) * 10_000_000, at: start + Double(second)) }
        for second in 11...30 { rate.record(100_000_000 + Int64(second - 10) * 1_000, at: start + Double(second)) }
        #expect(rate.bytesPerSecond(at: start + 30) == 1_000)
        #expect(rate.bytesPerSecond(at: start + 300)! < 100)
    }

    @Test("Starting over doesn't count the bytes from before")
    func restart() {
        var rate = TransferRate()
        rate.record(50_000_000, at: start)
        rate.record(0, at: start + 1)
        rate.record(2_000, at: start + 3)
        #expect(rate.bytesPerSecond(at: start + 3) == 1_000)
    }
}

@Suite("Mac polish", .serialized)
@MainActor
struct MacPolishTests {

    private func store() -> (FavoritesStore, UndoManager) {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return (FavoritesStore(defaults: UserDefaults(suiteName: "com.kizersolutions.strata.unit-tests.undo")!), undo)
    }

    @Test("Every change to the favorites can be undone and redone")
    func undoFavorites() {
        let (store, undo) = store()
        store.favorites.forEach { store.remove(id: $0.id) }
        let places = ["a/", "b/", "c/"].map { Favorite(account: .azure("acct"), container: "c", prefix: $0) }
        places.forEach { store.add($0) }
        let before = store.favorites
        let edits: [(FavoritesStore.Edit, String)] = [
            (.remove(places[1].id), "Remove from Sidebar"),
            (.rename(places[0].id, to: "Named"), "Rename"),
            (.move(places[0].id, to: 3), "Reorder"),
            (.move(places[2].id, to: 0), "Reorder"),
            (.move(places[1].id, to: 0), "Reorder"),
            (.add(Favorite(account: .azure("acct"), container: "c", prefix: "d/"), at: 1), "Add to Sidebar"),
        ]
        for (edit, name) in edits {
            undo.beginUndoGrouping()
            #expect(store.perform(edit, undo: undo))
            undo.endUndoGrouping()
            let after = store.favorites
            #expect(after != before)
            #expect(undo.undoActionName == name)
            undo.undo()
            #expect(store.favorites == before)
            #expect(undo.redoActionName == name)
            undo.redo()
            #expect(store.favorites == after)
            undo.undo()
        }
        store.favorites.forEach { store.remove(id: $0.id) }
    }

    @Test("Cancel All stops the running and the waiting, and says so once")
    func cancelAll() async {
        let queue = TransferQueue()
        let provider = FolderProvider(containers: [], listings: [:])
        var changes = 0, enqueues = 0
        let center = NotificationCenter.default
        let tokens = [
            center.addObserver(forName: .transferQueueDidChange, object: queue, queue: nil) { _ in MainActor.assumeIsolated { changes += 1 } },
            center.addObserver(forName: .transferQueueDidEnqueue, object: queue, queue: nil) { _ in MainActor.assumeIsolated { enqueues += 1 } },
        ]
        defer { tokens.forEach(center.removeObserver) }
        queue.batchUpdates {
            for index in 0..<200 {
                queue.enqueueUpload(
                    fileURL: URL(fileURLWithPath: "/tmp/\(index)"), key: "\(index)", container: StorageContainer(name: "c"),
                    destination: "c", contentType: nil, plan: UploadPlan(byteCount: 1, target: .s3), provider: provider
                )
            }
        }
        #expect(enqueues == 1)
        #expect(changes <= 3, "one for the batch, and one for each transfer that started")
        changes = 0
        queue.cancelAll()
        #expect(changes == 1)
        for _ in 0..<6000 where queue.hasActive { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(!queue.hasActive)
        #expect(queue.transfers.allSatisfy { $0.state == .cancelled && $0.isRetryable })
    }

    @Test("A toolbar without Back and Forward gets them, once")
    func historyButtons() throws {
        StrataDefaults.hasAddedHistoryButtons = false
        let controller = BrowserWindowController(isPrimary: false)
        let toolbar = try #require(controller.window?.toolbar)
        let ids = { toolbar.items.map(\.itemIdentifier.rawValue) }
        #expect(ids().filter { $0 == "history" }.count == 1)
        #expect(StrataDefaults.hasAddedHistoryButtons)

        let group = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "history" } as? NSToolbarItemGroup)
        _ = controller.browser.validateToolbarItem(group)
        #expect(group.subitems.map(\.isEnabled) == [false, false])
        controller.browser.showAsList(nil)   // other suites, running alongside, change the default
        controller.browser.content.location = BrowserLocation(container: "c", prefix: "")
        controller.browser.content.location = BrowserLocation(container: "c", prefix: "a/")
        _ = controller.browser.validateToolbarItem(group)
        #expect(group.subitems.map(\.isEnabled) == [true, false])
        controller.close()
    }

    @Test("Hiding the path bar gives its room to the listing")
    func pathBar() {
        let content = BrowserContentViewController()
        content.loadViewIfNeeded()
        content.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        content.view.layoutSubtreeIfNeeded()
        let shown = content.list.view.frame.height
        content.showsPathBar = false
        content.view.layoutSubtreeIfNeeded()
        #expect(content.list.view.frame.height == 400)
        content.showsPathBar = true
        content.view.layoutSubtreeIfNeeded()
        #expect(content.list.view.frame.height == shown)
        #expect(shown < 400)
    }

    @Test("No two menu commands share a shortcut")
    func shortcuts() {
        let menu = MainMenu.build(target: AppDelegate(), favoritesMenuDelegate: FavoritesMenuController())
        var seen: [String: String] = [:]
        func walk(_ menu: NSMenu) {
            for item in menu.items {
                if let submenu = item.submenu { walk(submenu) }
                guard !item.keyEquivalent.isEmpty else { continue }
                let shortcut = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
                #expect(seen[shortcut] == nil, "\(item.title) and \(seen[shortcut] ?? "")")
                seen[shortcut] = item.title
            }
        }
        walk(menu)
        #expect(seen.count > 30)
    }
}
