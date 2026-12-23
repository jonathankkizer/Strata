import AppKit
import Foundation
import Testing
@testable import Strata

private func file(_ key: String, _ size: Int64 = 1) -> StorageObject { StorageObject(key: key, size: size) }
private func folder(_ key: String) -> StorageObject { StorageObject(key: key, isPrefix: true) }

@Suite("Planning copies and renames")
struct CopyPlanningTests {

    @Test("Names and parents of keys", arguments: [
        ("logs/2026/a.csv", "logs/2026/", "a.csv"), ("logs/2026/", "logs/", "2026"), ("a", "", "a"), ("a/", "", "a"),
    ])
    func paths(key: String, parent: String, name: String) {
        #expect(CopyPlanning.parent(of: key) == parent && CopyPlanning.name(of: key) == name)
    }

    @Test("A folder brings everything in it, marker included, under its own name")
    func folderCopy() throws {
        let contents = ["x/logs/": [file("x/logs/", 0), file("x/logs/a"), file("x/logs/deep/b")]]
        let planned = try CopyPlanning.plan([folder("x/logs/"), file("x/c")], contents: contents, into: "to/", inSameContainer: true)
        #expect(planned.map(\.key) == ["to/c", "to/logs/", "to/logs/a", "to/logs/deep/b"])
        #expect(planned.map(\.root) == [nil, "to/logs/", "to/logs/", "to/logs/"])
        #expect(throws: CopyPlanning.Problem.intoItself("logs")) {
            try CopyPlanning.plan([folder("x/logs/")], contents: contents, into: "x/logs/deep/", inSameContainer: true)
        }
        #expect(try CopyPlanning.plan([folder("x/logs/")], contents: contents, into: "x/logs/deep/", inSameContainer: false).count == 3)
    }

    @Test("A Data Lake folder's directories are recognised, and its renames refused")
    func dataLake() {
        let contents = [file("logs/2026", 0), file("logs/2026/a"), file("logs/empty", 0)]
        #expect(CopyPlanning.directories(in: contents) == ["logs/2026"])
        #expect(throws: CopyPlanning.Problem.dataLake) { try CopyPlanning.rename(contents, from: "logs/", to: "new/") }
        #expect(throws: Never.self) { try CopyPlanning.rename([file("logs/2026", 5), file("logs/2026/a")], from: "logs/", to: "new/") }
    }

    @Test("Names that would mean something else are refused", arguments: ["", " ", "a/b", "..", "a\nb", String(repeating: "x", count: 1001)])
    func badNames(name: String) {
        #expect(CopyPlanning.problem(withName: name) != nil)
        #expect(CopyPlanning.problem(withName: "report 2.csv") == nil)
    }

    @Test("Things can't be dropped back where they are, or inside themselves")
    func drops() {
        let here = ProviderAccount.s3(profile: "a")
        func drag(_ object: StorageObject) -> [ObjectDrag] { [ObjectDrag(account: here, container: "c", object: object)] }
        #expect(!ObjectDrag.canDrop(drag(file("x/a")), at: BrowserLocation(container: "c", prefix: "x/"), in: here))
        #expect(!ObjectDrag.canDrop(drag(folder("x/")), at: BrowserLocation(container: "c", prefix: "x/y/"), in: here))
        #expect(ObjectDrag.canDrop(drag(file("x/a")), at: BrowserLocation(container: "c", prefix: ""), in: here))
        #expect(ObjectDrag.canDrop(drag(folder("x/")), at: BrowserLocation(container: "other", prefix: "x/y/"), in: here))
        #expect(ObjectDrag.canDrop(drag(file("x/a")), at: BrowserLocation(container: "c", prefix: "x/"), in: .s3(profile: "b")))
        #expect(!ObjectDrag.canDrop([], at: BrowserLocation(container: "c", prefix: ""), in: here))
    }
}

@Suite("Planning folder downloads")
struct FolderDownloadPlanTests {

    @Test("A key can't put a file outside the folder it's downloaded to")
    func traversal() {
        let plan = FolderDownloadPlan([file("logs/../../evil"), file("logs/./a"), file("logs//b"), file("logs/ok/c")], under: "logs/")
        #expect(plan.files.map(\.path).sorted() == ["__/__/evil", "_/a", "_/b", "ok/c"].sorted())
        for path in plan.files.map(\.path) + plan.folders {
            #expect(!path.split(separator: "/", omittingEmptySubsequences: false).contains { ["", ".", ".."].contains($0) })
        }
    }

    @Test("Empty folders are kept, and an object that shares a folder's name gets another")
    func shape() {
        let plan = FolderDownloadPlan([file("x/", 0), file("x/empty/", 0), file("x/Data", 3), file("x/data/a"), file("x/lake", 0), file("x/lake/b")], under: "x/")
        #expect(plan.folders == ["empty", "data", "lake"])
        #expect(plan.files.map(\.path) == ["Data 2", "data/a", "lake/b"])
    }
}

@MainActor
@Suite("Copying objects")
struct ObjectCopierTests {
    private let one = StorageContainer(name: "one"), two = StorageContainer(name: "two")

    private func run(_ copier: ObjectCopier, retryAfter fix: (() -> Void)? = nil) async -> TransferItem {
        let queue = TransferQueue()
        queue.enqueueCopy(copier, byteCount: 5, contentType: nil, destination: "")
        await settle { !queue.hasActive }
        if let fix {
            fix()
            queue.retry(queue.transfers[0])
            await settle { !queue.hasActive }
        }
        return queue.transfers[0]
    }
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func rename(_ store: MemoryProvider) -> ObjectCopier {
        ObjectCopier(sourceKey: "a", sourceContainer: one, source: store, key: "b", container: one, destination: store, replacesExisting: false, removesOriginal: true)
    }

    @Test("Within an account the service copies; between accounts it's down and up again")
    func routes() async {
        let here = MemoryProvider(["one": ["a": "hello"], "two": [:]])
        #expect(await run(ObjectCopier(sourceKey: "a", sourceContainer: one, source: here, key: "x/a", container: two, destination: here, replacesExisting: false, removesOriginal: false)).state == .completed)
        #expect(here.operations == ["copy a x/a"] && here.text("two", "x/a") == "hello" && here.text("one", "a") == "hello")

        let there = MemoryProvider(["two": [:]], name: "other", kind: .azureBlob)
        let item = await run(ObjectCopier(sourceKey: "a", sourceContainer: one, source: here, key: "a", container: two, destination: there, replacesExisting: false, removesOriginal: false))
        #expect(item.state == .completed && !item.isServerSide && there.text("two", "a") == "hello")
        #expect(there.operations == ["upload a"])
        #expect(item.predictedEvent?.eventName == "PutBlob")
    }

    @Test("A rename removes the original only after the copy")
    func rename() async {
        let store = MemoryProvider(["one": ["a": "hello"]])
        #expect(await run(rename(store)).state == .completed)
        #expect(store.operations == ["copy a b", "delete a"] && store.keys("one") == ["b"])
    }

    @Test("An original changed while it was being copied is kept")
    func changedMeanwhile() async {
        let store = MemoryProvider(["one": ["a": "hello"]])
        store.afterCopy = { $0.put("one", "a", "newer") }
        guard case .failed = await run(rename(store)).state else { Issue.record("should have failed"); return }
        #expect(store.text("one", "a") == "newer" && !store.operations.contains("delete a"))
    }

    @Test("A rename never takes a name that's in use")
    func taken() async {
        let store = MemoryProvider(["one": ["a": "hello", "b": "precious"]])
        guard case .failed = await run(rename(store)).state else { Issue.record("should have failed"); return }
        #expect(store.text("one", "a") == "hello" && store.text("one", "b") == "precious")
    }

    @Test("Retrying a rename whose original couldn't be deleted finishes it, without copying again")
    func retry() async {
        let store = MemoryProvider(["one": ["a": "hello"]])
        store.refusesDeletes = true
        let item = await run(rename(store), retryAfter: { store.refusesDeletes = false })
        #expect(item.state == .completed)
        #expect(store.operations == ["copy a b", "delete a"] && store.keys("one") == ["b"])
    }

    @Test("A folder downloads whole, and says when it's all there")
    func folderDownload() async throws {
        let store = MemoryProvider(["one": ["logs/a.txt": "A", "logs/deep/b.txt": "B", "logs/empty/": "", "logs2/c": "C"]])
        let there = FileManager.default.temporaryDirectory.appendingPathComponent("strata-tree-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: there) }
        let queue = TransferQueue()
        var ended: Error??
        try await FolderDownload.start(folder("logs/"), in: one, provider: store, to: there, queue: queue) { ended = .some($0) }
        await settle { ended != nil }
        #expect(ended != nil && ended! == nil)
        let found = FileManager.default.enumerator(atPath: there.path)!.allObjects as! [String]
        #expect(found.sorted() == ["a.txt", "deep", "deep/b.txt", "empty"])
        #expect(try String(contentsOf: there.appendingPathComponent("deep/b.txt"), encoding: .utf8) == "B")
    }
}

/// The browser end of it. Serialized: these share the one transfer queue and pasteboard.
@MainActor
@Suite("File operations in the browser", .serialized)
struct BrowserFileOperationTests {

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func browsing(_ store: MemoryProvider, others: [MemoryProvider] = [], at prefix: String = "", columns: Bool = false, _ body: @MainActor (BrowserSplitViewController) async throws -> Void) async throws {
        let account = StrataDefaults.lastAccount, location = StrataDefaults.lastLocation, mode = StrataDefaults.browseMode
        let browser = BrowserSplitViewController()
        browser.makeProvider = { wanted in ([store] + others).first { $0.account == wanted } ?? store }
        browser.answersQuestions = { _ in true }
        browser.loadViewIfNeeded()
        let window = NSWindow(contentViewController: browser)
        window.isReleasedWhenClosed = false
        columns ? browser.showAsColumns(nil) : browser.showAsList(nil)
        browser.connect(account: store.account, restoring: BrowserLocation(container: "one", prefix: prefix))
        await settle { columns ? browser.content.columns.rowCount(inColumnAt: 0) > 0 : !browser.content.list.displayedObjects.isEmpty }
        try await body(browser)
        browser.cancelPendingWork()
        window.close()
        StrataDefaults.lastAccount = account
        StrataDefaults.lastLocation = location
        StrataDefaults.browseMode = mode
    }

    @Test("A new folder appears, selected; a name in use is refused")
    func newFolder() async throws {
        let store = MemoryProvider(["one": ["old/a": "1"]])
        try await browsing(store) { browser in
            let here = BrowserLocation(container: "one", prefix: "")
            await browser.createFolder(named: "new", in: here, provider: store, content: browser.content)
            await settle { browser.content.list.selectedObjects().map(\.key) == ["new/"] }
            #expect(browser.content.list.selectedObjects().map(\.key) == ["new/"] && store.keys("one") == ["new/", "old/a"])
            await browser.createFolder(named: "old", in: here, provider: store, content: browser.content)
            #expect(browser.lastExplanation?.contains("already") == true)
            await browser.createFolder(named: "a/b", in: here, provider: store, content: browser.content)
            #expect(store.keys("one") == ["new/", "old/a"])
        }
    }

    /// Types a new name over the selected row's, as Return and typing would.
    private func type(_ name: String, in browser: BrowserSplitViewController, key: Selector = #selector(NSResponder.insertNewline(_:))) throws {
        let editor = try #require(browser.view.window?.firstResponder as? NSTextView)
        editor.string = name
        editor.doCommand(by: key)
    }

    @Test("Renaming in place, in both views", arguments: [false, true])
    func rename(columns: Bool) async throws {
        let store = MemoryProvider(["one": ["report.csv": "x", "taken.csv": "y"]])
        try await browsing(store, columns: columns) { browser in
            @MainActor func choose(_ key: String) { columns ? browser.content.columns.select(keys: [key], inColumnAt: 0) : browser.content.list.select(keys: [key]) }
            choose("report.csv")
            browser.renameSelection(nil)
            let editor = try #require(browser.view.window?.firstResponder as? NSTextView)
            #expect(editor.selectedRange() == NSRange(location: 0, length: 6))   // not the extension

            try type("never", in: browser, key: #selector(NSResponder.cancelOperation(_:)))
            #expect(store.keys("one") == ["report.csv", "taken.csv"])

            browser.renameSelection(nil)
            try type("taken.csv", in: browser)
            await settle { browser.lastExplanation != nil }
            #expect(browser.lastExplanation?.contains("taken") == true && store.text("one", "report.csv") == "x")

            await settle { browser.content.selection.map(\.key) == ["report.csv"] }
            browser.renameSelection(nil)
            try type("final.csv", in: browser)
            await settle { store.keys("one") == ["final.csv", "taken.csv"] && browser.content.selection.map(\.key) == ["final.csv"] }
            #expect(store.keys("one") == ["final.csv", "taken.csv"])
            #expect(browser.content.selection.map(\.key) == ["final.csv"])
        }
    }

    @Test("Renaming a folder moves everything in it")
    func renameFolder() async throws {
        let store = MemoryProvider(["one": ["logs/a": "1", "logs/deep/b": "2", "logs2/c": "3"]])
        try await browsing(store) { browser in
            #expect(await browser.rename(folder("logs/"), to: "old", in: StorageContainer(name: "one"), provider: store))
            await settle { store.keys("one") == ["logs2/c", "old/a", "old/deep/b"] }
            #expect(store.keys("one") == ["logs2/c", "old/a", "old/deep/b"])
            #expect(await !browser.rename(folder("old/"), to: "logs2", in: StorageContainer(name: "one"), provider: store))
        }
    }

    @Test("Copy and paste copies between folders; pasted where it came from, it's a duplicate")
    func copyPaste() async throws {
        let store = MemoryProvider(["one": ["a.txt": "1", "logs/b": "2", "to/z": "3"]])
        try await browsing(store) { browser in
            let list = browser.content.list
            list.select(keys: ["a.txt", "logs/"])
            list.copy(nil)
            browser.paste(nil)
            await settle { store.keys("one").contains("a 2.txt") && store.keys("one").contains("logs 2/b") }
            #expect(store.keys("one") == ["a 2.txt", "a.txt", "logs 2/b", "logs/b", "to/z"])
            browser.content.location = BrowserLocation(container: "one", prefix: "to/")
            browser.paste(nil)
            await settle { store.keys("one").contains("to/a.txt") && store.keys("one").contains("to/logs/b") }
            #expect(store.text("one", "to/a.txt") == "1" && store.text("one", "to/logs/b") == "2")
            #expect(store.text("one", "a.txt") == "1")
        }
    }

    @Test("Pasting into another account carries the bytes across, once it's been agreed")
    func acrossAccounts() async throws {
        let source = MemoryProvider(["src": ["logs/b": "2"]], name: "elsewhere")
        let store = MemoryProvider(["one": ["z": "3"]])
        try await browsing(store, others: [source]) { browser in
            var asked = ""
            browser.answersQuestions = { asked = $0.informativeText; return false }
            let drags = [ObjectDrag(account: source.account, container: "src", object: folder("logs/"))]
            browser.copyObjects(drags, to: BrowserLocation(container: "one", prefix: ""))
            await settle { !asked.isEmpty }
            #expect(asked.contains("metadata") && asked.contains("elsewhere"))
            try? await Task.sleep(for: .milliseconds(50))
            #expect(store.keys("one") == ["z"])
            browser.answersQuestions = { _ in true }
            browser.copyObjects(drags, to: BrowserLocation(container: "one", prefix: ""))
            await settle { store.text("one", "logs/b") != nil }
            #expect(store.text("one", "logs/b") == "2" && source.keys("src") == ["logs/b"])
        }
    }

    @Test("A temporary link goes on the pasteboard, and the status line says until when")
    func link() async throws {
        let store = MemoryProvider(["one": ["a b.txt": "1"]])
        try await browsing(store) { browser in
            browser.content.list.select(keys: ["a b.txt"])
            let item = NSMenuItem(title: "", action: #selector(BrowserSplitViewController.copyTemporaryLink(_:)), keyEquivalent: "")
            item.tag = 3600
            #expect(browser.validateUserInterfaceItem(item))
            browser.copyTemporaryLink(item)
            await settle { browser.content.statusText.hasPrefix("Link copied") }
            #expect(NSPasteboard.general.string(forType: .string) == "https://one.example/a%20b.txt?sig=x")
        }
    }

    @Test("Folders can be downloaded, but not linked to")
    func validation() async throws {
        try await browsing(MemoryProvider(["one": ["logs/b": "2"]])) { browser in
            browser.content.list.select(keys: ["logs/"])
            @MainActor func isValid(_ action: Selector) -> Bool { browser.validateUserInterfaceItem(NSMenuItem(title: "", action: action, keyEquivalent: "")) }
            #expect(isValid(#selector(BrowserSplitViewController.downloadSelection(_:))))
            #expect(isValid(#selector(BrowserSplitViewController.renameSelection(_:))))
            #expect(!isValid(#selector(BrowserSplitViewController.copyTemporaryLink(_:))))
        }
    }
}
