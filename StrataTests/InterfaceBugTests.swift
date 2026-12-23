import Testing
import AppKit
@testable import Strata

/// The interface half of the December 2026 review, driven through the real controllers.
@Suite("Interface bugs", .serialized)
@MainActor
struct InterfaceBugTests {

    private func blob(_ key: String) -> StorageObject { StorageObject(key: key, size: 1) }
    private func folder(_ key: String) -> StorageObject { StorageObject(key: key, isPrefix: true) }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Runs `body` and puts back the settings that connecting and browsing change.
    private func keepingDefaults(_ body: @MainActor () async -> Void) async {
        let account = StrataDefaults.lastAccount, location = StrataDefaults.lastLocation, mode = StrataDefaults.browseMode
        await body()
        StrataDefaults.lastAccount = account
        StrataDefaults.lastLocation = location
        StrataDefaults.browseMode = mode
    }

    private func subview<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool = { _ in true }) -> T? {
        if let found = view as? T, matches(found) { return found }
        for child in view.subviews {
            if let found = subview(type, in: child, where: matches) { return found }
        }
        return nil
    }

    private func browser(_ providers: [String: FolderProvider]) -> BrowserSplitViewController {
        let browser = BrowserSplitViewController()
        browser.makeProvider = { providers[$0.name]! }
        browser.loadViewIfNeeded()
        browser.showAsList(nil)
        return browser
    }

    // MARK: - Toolbar

    @Test("The customisation palette gets its own copies of the toolbar's controls")
    func paletteCopies() {
        let controller = BrowserWindowController(isPrimary: false)
        let toolbar = controller.window!.toolbar!
        for name in ["viewMode", "transfers"] {
            let id = NSToolbarItem.Identifier(name)
            let live = controller.toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: true)
            let shown = controller.toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: false)
            #expect(live?.view != nil && shown?.view != nil && live?.view !== shown?.view)
            #expect(live?.menuFormRepresentation != nil)
        }
        let search = NSToolbarItem.Identifier("search")
        #expect(controller.toolbar(toolbar, itemForItemIdentifier: search, willBeInsertedIntoToolbar: true)
            !== controller.toolbar(toolbar, itemForItemIdentifier: search, willBeInsertedIntoToolbar: false))
    }

    // MARK: - Connecting

    @Test("Refresh tries a failed connection again, and lands where it was headed")
    func retryConnection() async {
        await keepingDefaults {
            let provider = FolderProvider(containers: ["one", "two"], listings: ["logs/": [blob("logs/a")]])
            provider.failing = true
            let browser = browser(["acct": provider])
            browser.connect(account: .s3(profile: "acct"), restoring: BrowserLocation(container: "two", prefix: "logs/"))
            let tryAgain = { self.subview(NSButton.self, in: browser.content.list.view) { $0.title == "Try Again" && !$0.isHiddenOrHasHiddenAncestor } }
            await settle { tryAgain() != nil }
            #expect(tryAgain() != nil)
            provider.failing = false
            browser.refreshListing(nil)
            await settle { !browser.content.list.displayedObjects.isEmpty }
            #expect(browser.content.location == BrowserLocation(container: "two", prefix: "logs/"))
        }
    }

    @Test("A new account's window shows nothing of the last one, in either view")
    func accountChangeClearsBothViews() async {
        await keepingDefaults {
            let old = FolderProvider(containers: ["data"], listings: ["": [blob("old")]])
            let new = FolderProvider(containers: ["data"], listings: ["": [blob("new")]])
            let browser = browser(["old": old, "new": new])
            browser.connect(account: .s3(profile: "old"))
            await settle { !browser.content.list.displayedObjects.isEmpty }
            browser.showAsColumns(nil)
            browser.connect(account: .s3(profile: "new"))
            await settle { browser.content.columns.rowCount(inColumnAt: 0) == 1 }
            browser.showAsList(nil)
            await settle { browser.content.list.displayedObjects.map(\.key) == ["new"] }
            #expect(browser.content.list.displayedObjects.map(\.key) == ["new"])
        }
    }

    @Test("Going back to another container lists its folder once, not its root as well")
    func backListsOnce() async {
        await keepingDefaults {
            let provider = FolderProvider(containers: ["one", "two"], listings: [
                "": [folder("logs/")], "logs/": [blob("logs/a")],
            ])
            let browser = browser(["acct": provider])
            browser.connect(account: .s3(profile: "acct"), restoring: BrowserLocation(container: "one", prefix: "logs/"))
            await settle { browser.content.list.displayedObjects.count == 1 }
            browser.sidebar.select(StorageContainer(name: "two"))
            await settle { browser.content.list.displayedObjects.map(\.key) == ["logs/"] }
            let before = provider.listCount
            browser.goBack(nil)
            await settle { browser.content.list.displayedObjects.map(\.key) == ["logs/a"] }
            #expect(browser.content.location == BrowserLocation(container: "one", prefix: "logs/"))
            #expect(provider.listCount == before + 1)
        }
    }

    // MARK: - Refreshing after transfers

    @Test("A batch of uploads refreshes the folder once; downloads don't at all")
    func refreshAfterTransfers() async {
        await keepingDefaults {
            let provider = FolderProvider(containers: ["c"], listings: ["": [blob("a")]])
            let other = FolderProvider(containers: ["c"], listings: [:], account: "other")
            let browser = browser(["acct": provider])
            browser.connect(account: .s3(profile: "acct"))
            await settle { browser.content.list.displayedObjects.count == 1 }
            let before = provider.listCount
            let queue = TransferQueue.shared
            @MainActor func upload(_ key: String, _ provider: FolderProvider) {
                queue.enqueueUpload(
                    fileURL: URL(fileURLWithPath: "/tmp/\(key)"), key: key, container: StorageContainer(name: "c"),
                    destination: "c", contentType: nil, plan: UploadPlan(byteCount: 1, target: .s3), provider: provider
                )
            }
            upload("elsewhere", other)
            let landing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            queue.enqueueDownload(object: blob("a"), container: StorageContainer(name: "c"), to: landing, provider: provider)
            await settle { !queue.hasActive }
            try? await Task.sleep(for: .milliseconds(500))
            #expect(provider.listCount == before)

            for index in 0..<12 { upload("new\(index)", provider) }
            await settle { !queue.hasActive && provider.listCount > before }
            try? await Task.sleep(for: .milliseconds(400))
            #expect(provider.listCount == before + 1)
            queue.clearFinished()
        }
    }

    // MARK: - Columns

    @Test("Moving back a column takes the inspector with it")
    func columnFocusReports() async {
        let provider = FolderProvider(containers: [], listings: [
            "": [folder("a/"), blob("z")], "a/": [blob("a/one"), blob("a/two")],
        ])
        let columns = ColumnBrowserViewController()
        let window = NSWindow(contentViewController: columns)
        columns.provider = provider
        var reported: [String] = []
        columns.onSelectionChange = { reported = $0.map(\.key) }
        columns.show(BrowserLocation(container: "c", prefix: ""))
        await settle { columns.rowCount(inColumnAt: 0) == 2 }
        columns.select(keys: ["a/"], inColumnAt: 0)
        await settle { columns.rowCount(inColumnAt: 1) == 2 }
        columns.openSelection()
        #expect(reported == ["a/one"])
        columns.navigateUp()
        #expect(columns.selection.map(\.key) == ["a/"])
        #expect(reported == ["a/"])
        window.close()
    }

    @Test("Switching views reports the selection of the view now on screen")
    func modeSwitchReports() async {
        let provider = FolderProvider(containers: [], listings: ["": [blob("a")]])
        let content = BrowserContentViewController()
        content.loadViewIfNeeded()
        content.provider = provider
        content.location = BrowserLocation(container: "c", prefix: "")
        await settle { content.list.displayedObjects.count == 1 }
        var reported: [String]?
        content.onSelectionChange = { reported = $0.map(\.key) }
        content.list.select(keys: ["a"])
        #expect(reported == ["a"])
        content.mode = .columns
        #expect(reported == [])
        // The list is hidden now, so what happens in it is nobody's business.
        content.list.select(keys: [])
        content.list.select(keys: ["a"])
        #expect(reported == [])
        content.mode = .list
        #expect(reported == ["a"])
    }

    // MARK: - Sheets and windows

    @Test("Return in the Connect sheet's name field connects")
    func returnConnects() async {
        var connected: ProviderAccount?
        let sheet = ConnectAccountViewController(
            loader: { _ in [] }, initialKind: .azureBlob, onConnect: { connected = $0 }, onCancel: {}
        )
        let window = NSWindow(contentViewController: sheet)
        sheet.viewDidAppear()
        let field = { self.subview(NSTextField.self, in: sheet.view) { $0.accessibilityLabel() == "Account name" }! }
        await settle { !field().isHidden }
        let hint = { self.subview(NSTextField.self, in: sheet.view) { $0.stringValue.contains("lowercase letters") } }

        func type(_ text: String) {
            window.makeFirstResponder(field())
            let editor = field().currentEditor() as! NSTextView
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        type("Not_Valid")
        #expect(hint() != nil)
        window.firstResponder?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(connected == nil)
        type("prodaccount")
        #expect(hint() == nil)
        window.firstResponder?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(connected == .azure("prodaccount"))
        window.close()
    }

    @Test("The Connect sheet's list fills the sheet")
    func connectListWidth() async {
        let account = ConnectableAccount(awsProfile: AWSProfile(name: "default", isSSO: false, assumesRole: false))
        let sheet = ConnectAccountViewController(loader: { _ in [account] }, initialKind: .s3, onConnect: { _ in }, onCancel: {})
        let window = NSWindow(contentViewController: sheet)
        sheet.viewDidAppear()
        await settle { subview(NSTableView.self, in: sheet.view)?.numberOfRows == 1 }
        sheet.view.layoutSubtreeIfNeeded()
        let table = subview(NSTableView.self, in: sheet.view)!
        #expect(table.enclosingScrollView!.frame.width == sheet.view.frame.width - 40)
        window.close()
    }

    @Test("Welcome's list of saved places has room to show them")
    func welcomeList() {
        let welcome = WelcomeWindowController()
        let content = welcome.window!.contentView!
        content.layoutSubtreeIfNeeded()
        let table = subview(NSTableView.self, in: content)!
        #expect(table.enclosingScrollView!.frame.height > 200)
        #expect(table.enclosingScrollView!.frame.width > 250)
    }

    @Test("Delete stays off until the sheet has said whether it can be undone, then works")
    func deleteButton() async {
        let provider = FolderProvider(containers: [], listings: [:])
        var finished = false
        let sheet = DeleteConfirmationViewController(
            selection: [blob("a")], container: StorageContainer(name: "c"), provider: provider
        ) { _ in finished = true }
        let window = NSWindow(contentViewController: sheet)
        let button = subview(NSButton.self, in: sheet.view) { $0.title == "Delete" }!
        #expect(!button.isEnabled)
        sheet.viewDidAppear()
        await settle { button.isEnabled }
        button.performClick(nil)
        await settle { finished }
        #expect(provider.deleted == ["a"])
        window.close()
    }

    // MARK: - Sidebar

    @Test("Favorites can be reordered, and the first one dragged in")
    func sidebarDrops() throws {
        let sidebar = ContainerSidebarViewController()
        sidebar.loadViewIfNeeded()
        sidebar.currentAccount = .s3(profile: "acct")
        sidebar.setContainers([StorageContainer(name: "bucket")])
        let outline = try #require(subview(NSOutlineView.self, in: sidebar.view))
        let place = LocationDrag(account: .s3(profile: "acct"), location: BrowserLocation(container: "bucket", prefix: "x/"))
        let drag = FakeDrag.of(place.pasteboardItem())
        if FavoritesStore.shared.isEmpty {
            #expect(sidebar.outlineView(outline, validateDrop: drag, proposedItem: outline.item(atRow: 0), proposedChildIndex: 0) == .copy)
        }

        let favorites = ["p/", "q/"].map { Favorite(account: .s3(profile: "test-acct"), container: "bucket", prefix: $0) }
        favorites.forEach { FavoritesStore.shared.add($0) }
        defer { favorites.forEach { FavoritesStore.shared.remove(id: $0.id) } }
        let reorder = FakeDrag.of(LocationDrag(
            account: favorites[1].account, location: favorites[1].location, favoriteID: favorites[1].id
        ).pasteboardItem())
        let row = FavoritesStore.shared.favorites.firstIndex(of: favorites[0])! + 1
        #expect(sidebar.outlineView(outline, validateDrop: reorder, proposedItem: outline.item(atRow: row), proposedChildIndex: -1) == .move)

        let files = FakeDrag.of(NSURL(fileURLWithPath: "/tmp"))
        let bucketRow = outline.numberOfRows - 1
        #expect(sidebar.outlineView(outline, validateDrop: files, proposedItem: outline.item(atRow: bucketRow), proposedChildIndex: -1) == .copy)
        // Another account's saved place still isn't somewhere to upload to.
        #expect(sidebar.outlineView(outline, validateDrop: files, proposedItem: outline.item(atRow: row), proposedChildIndex: -1) == [])
    }

    // MARK: - Smaller things

    @Test("A folder's closing slash doesn't affect where it sorts")
    func folderOrder() {
        let sorted = [folder("logs-old/"), folder("logs/"), folder("logs 2/")].sorted(by: BrowseSort().areInOrder)
        #expect(sorted.first?.key == "logs/")
    }

    @Test("A path with an empty folder name in it survives being taken apart", arguments: ["a//b/", "/", "//", "a/b/", ""])
    func emptySegments(prefix: String) {
        let location = BrowserLocation(container: "c", prefix: prefix)
        #expect(location.segments.map { $0 + "/" }.joined() == prefix)
    }

    @Test("A preview of a name with no extension borrows one from its type")
    func previewExtension() {
        let object = StorageObject(key: "docs/report", size: 1, contentType: "application/pdf")
        let path = PreviewCache.relativePath(
            account: "a", container: "c", object: object,
            preferredExtension: BlobIcon.utType(for: object).preferredFilenameExtension
        )
        #expect(path.hasSuffix("/report.pdf"))
    }

    @Test("Restored tabs are named for where they'll open")
    func tabTitles() {
        let account = ProviderAccount.azure("prod")
        #expect(BrowserSession.Tab(account: account, container: "data", prefix: "a/b/", mode: 0).title == "b")
        #expect(BrowserSession.Tab(account: account, container: "data", prefix: "", mode: 0).title == "data")
        #expect(BrowserSession.Tab(account: account, container: nil, prefix: "", mode: 0).title == "prod")
    }

    @Test("Release notes keep their bold, code and links")
    func releaseNotes() {
        let notes = UpdateAlertController.renderedReleaseNotes(body: "**Fixed** `az login` [more](https://example.com)")
        func attributes(at text: String) -> [NSAttributedString.Key: Any] {
            notes.attributes(at: (notes.string as NSString).range(of: text).location, effectiveRange: nil)
        }
        #expect((attributes(at: "Fixed")[.font] as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true)
        #expect((attributes(at: "az login")[.font] as? NSFont)?.isFixedPitch == true)
        #expect(attributes(at: "more")[.link] != nil)
    }
}

/// Serves fixed listings by prefix, the same in every container, and counts the asking.
final class FolderProvider: StorageProvider, @unchecked Sendable {
    private let containers: [String]
    private let listings: [String: [StorageObject]]
    private let name: String
    private let lock = NSLock()
    private var lists = 0
    private var gone: [String] = []
    private var isFailing = false

    init(containers: [String], listings: [String: [StorageObject]], account: String = "acct") {
        self.containers = containers
        self.listings = listings
        name = account
    }

    var listCount: Int { lock.withLock { lists } }
    var deleted: [String] { lock.withLock { gone } }
    var failing: Bool {
        get { lock.withLock { isFailing } }
        set { lock.withLock { isFailing = newValue } }
    }

    var kind: ProviderKind { .s3 }
    var displayName: String { name }
    func listContainers() async throws -> [StorageContainer] {
        if failing { throw URLError(.notConnectedToInternet) }
        return containers.map { StorageContainer(name: $0) }
    }
    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] {
        lock.withLock { lists += 1 }
        return listings[prefix] ?? []
    }
    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata { throw CancellationError() }
    func objectURL(forKey key: String, in container: StorageContainer) -> URL? { nil }
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func delete(key: String, in container: StorageContainer) async throws { lock.withLock { gone.append(key) } }
    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] { [] }
    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery { .unknown }
}

/// Just enough of a drag to ask a view what it would do with it.
@MainActor private final class FakeDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()

    static func of(_ item: any NSPasteboardWriting) -> FakeDrag {
        let drag = FakeDrag()
        drag.draggingPasteboard.clearContents()
        drag.draggingPasteboard.writeObjects([item])
        return drag
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
