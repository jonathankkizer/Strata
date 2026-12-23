import Testing
import AppKit
@testable import Strata

/// What's on screen has to describe what's selected now. From the December 2026 review.
@Suite("Interface state", .serialized)
@MainActor
struct InterfaceStateTests {

    private func blob(_ key: String) -> StorageObject { StorageObject(key: key, size: 1) }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func loadedList(_ provider: GatedProvider) async -> ObjectListViewController {
        let list = ObjectListViewController()
        list.loadViewIfNeeded()
        list.provider = provider
        list.location = BrowserLocation(container: "c", prefix: "")
        await provider.release(page: [blob("a"), blob("b"), blob("c")])
        await provider.finish()
        await settle { list.displayedObjects.count == 3 }
        return list
    }

    @Test("Going somewhere else tells the inspector nothing is selected")
    func navigationClearsSelection() async {
        let provider = GatedProvider()
        let list = await loadedList(provider)
        var reported: [String]?
        list.onSelectionChange = { reported = $0.map(\.key) }
        list.select(keys: ["b"])
        #expect(reported == ["b"])
        list.location = BrowserLocation(container: "c", prefix: "elsewhere/")
        #expect(reported == [])
    }

    @Test("A selection made during a refresh survives it")
    func selectionDuringRefresh() async {
        let provider = GatedProvider()
        let list = await loadedList(provider)
        list.select(keys: ["a"])
        list.reload()
        try? await Task.sleep(for: .milliseconds(30))
        list.select(keys: ["c"])
        await provider.release(page: [blob("a"), blob("b"), blob("c"), blob("d")])
        await provider.finish()
        await settle { list.displayedObjects.count == 4 }
        #expect(list.selectedObjects().map(\.key) == ["c"])
    }

    @Test("Finishing one of two transfers moves progress forwards")
    func aggregateProgress() async {
        let queue = TransferQueue()
        let quick = StubbornProvider(), slow = StubbornProvider()
        func enqueue(_ key: String, _ provider: StubbornProvider) {
            queue.enqueueUpload(
                fileURL: URL(fileURLWithPath: "/tmp/\(key)"), key: key, container: StorageContainer(name: "c"),
                destination: "c", contentType: nil, plan: UploadPlan(byteCount: 100, target: .s3), provider: provider
            )
        }
        enqueue("slow", slow)
        enqueue("quick", quick)
        #expect(queue.aggregateFraction == 0)
        quick.release()
        await settle { queue.activeCount == 1 }
        #expect(queue.aggregateFraction == 0.5)
        slow.release()
        await settle { !queue.hasActive }
        // A new batch starts from nothing.
        let later = StubbornProvider()
        enqueue("later", later)
        #expect(queue.aggregateFraction == 0)
        later.release()
    }

    @Test("Whether a delete can be undone is asked again after a while")
    func recoveryExpires() async {
        let cache = RecoveryCache()
        let start = Date()
        _ = await cache.value(asOf: start) { .unknown }
        let soon = await cache.value(asOf: start.addingTimeInterval(60)) { .versioned }
        #expect(soon == .unknown)
        let later = await cache.value(asOf: start.addingTimeInterval(301)) { .versioned }
        #expect(later == .versioned)
    }
}
