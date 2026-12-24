import Testing
import AppKit
@testable import Strata

/// What was left of the interface half of the December 2026 review.
@Suite("Interface, the rest", .serialized)
@MainActor
struct InterfaceRemainingTests {

    private func blob(_ key: String) -> StorageObject { StorageObject(key: key, size: 1) }
    private func folder(_ key: String) -> StorageObject { StorageObject(key: key, isPrefix: true) }

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func connected(_ listings: [String: [StorageObject]], columns: Bool = false, _ body: @MainActor (BrowserSplitViewController) async -> Void) async {
        let account = StrataDefaults.lastAccount, location = StrataDefaults.lastLocation, mode = StrataDefaults.browseMode
        let provider = FolderProvider(containers: ["one", "two"], listings: listings)
        let browser = BrowserSplitViewController()
        browser.makeProvider = { _ in provider }
        browser.loadViewIfNeeded()
        columns ? browser.showAsColumns(nil) : browser.showAsList(nil)
        browser.connect(account: .s3(profile: "acct"))
        await settle { columns ? browser.content.columns.rowCount(inColumnAt: 0) > 0 : !browser.content.list.displayedObjects.isEmpty }
        await body(browser)
        StrataDefaults.lastAccount = account
        StrataDefaults.lastLocation = location
        StrataDefaults.browseMode = mode
    }

    // MARK: - Right-click

    @Test("Right-clicking a folder in Columns acts on it without opening it")
    func columnsRightClick() async {
        await connected(["": [folder("a/"), folder("b/")], "a/": [blob("a/1")], "b/": [blob("b/1")]], columns: true) { browser in
            let columns = browser.content.columns
            columns.select(keys: ["a/"], inColumnAt: 0)
            await settle { columns.openColumnLocations.count == 2 && columns.rowCount(inColumnAt: 1) == 1 }

            #expect(columns.chooseFromMenu("Copy Path", for: "b/", inColumnAt: 0))
            #expect(NSPasteboard.general.string(forType: .string) == "one/b")
            #expect(columns.openColumnLocations.last?.prefix == "a/")
            // Nothing carries over to the next command, wherever it comes from.
            #expect(browser.content.selection.map(\.key) == ["a/"])
        }
    }

    @Test("Right-clicking inside a selection acts on all of it; empty space, on nothing")
    func columnsRightClickSelection() async {
        await connected(["": [blob("1"), blob("2"), blob("3")]], columns: true) { browser in
            let columns = browser.content.columns
            columns.select(keys: ["1", "2"], inColumnAt: 0)
            #expect(columns.chooseFromMenu("Copy Name", for: "2", inColumnAt: 0))
            #expect(NSPasteboard.general.string(forType: .string) == "1\n2")
            #expect(columns.chooseFromMenu("Copy Name", for: "3", inColumnAt: 0))
            #expect(NSPasteboard.general.string(forType: .string) == "3")
            #expect(!columns.chooseFromMenu("Delete\u{2026}", for: nil, inColumnAt: 0))
            #expect(!columns.chooseFromMenu("Copy Name", for: nil, inColumnAt: 0))
        }
    }

    @Test("Open from the menu goes into the folder clicked, not the one already open")
    func columnsRightClickOpen() async {
        await connected(["": [folder("a/"), folder("b/")], "a/": [blob("a/1")], "b/": [blob("b/1")]], columns: true) { browser in
            let columns = browser.content.columns
            columns.select(keys: ["a/"], inColumnAt: 0)
            #expect(columns.chooseFromMenu("Open", for: "b/", inColumnAt: 0))
            #expect(columns.openColumnLocations.last?.prefix == "b/")
        }
    }

    @Test("The menu is checked like the menu bar: no address for a folder, and Hide when shown")
    func menuValidation() async {
        await connected(["": [folder("a/"), blob("1")]]) { browser in
            let list = browser.content.list
            let menu = list.contextMenu!
            @MainActor func item(_ title: String) -> NSMenuItem? { menu.menu.items.first { $0.title == title } }
            list.select(keys: ["a/"])
            #expect(!menu.validateMenuItem(item("Copy URL")!))
            #expect(menu.validateMenuItem(item("Copy Path")!))
            list.select(keys: ["1"])
            #expect(menu.validateMenuItem(item("Copy URL")!))
            let shown = !browser.splitViewItems.last!.isCollapsed
            let inspector = item("Show Inspector") ?? item("Hide Inspector")
            _ = menu.validateMenuItem(inspector!)
            #expect(inspector?.title == (shown ? "Hide Inspector" : "Show Inspector"))
        }
    }

    @Test("Every column but Name can be hidden from the heading menu")
    func headerMenu() {
        let list = ObjectListViewController()
        list.loadViewIfNeeded()
        let menu = list.headerMenu!
        #expect(menu.items.map(\.title) == ["Size", "Tier", "Date Modified", "Kind"])
        let size = menu.items[0]
        menu.performActionForItem(at: 0)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(size.state == .off)
        menu.performActionForItem(at: 0)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(size.state == .on)
    }

    // MARK: - Counting

    @Test("The status counts what's here, what's selected, and what's still coming")
    func status() async {
        #expect(BrowseStatus.text(count: 0, selected: 0, isLoading: true) == "Loading\u{2026}")
        #expect(BrowseStatus.text(count: 5000, selected: 0, isLoading: true) == "\(5000.formatted()) so far\u{2026}")
        #expect(BrowseStatus.text(count: 1, selected: 0, isLoading: false) == "1 item")
        await connected(["": [blob("1"), blob("2"), blob("3")]]) { browser in
            await settle { browser.content.statusText == "3 items" }
            #expect(browser.content.statusText == "3 items")
            browser.content.list.select(keys: ["1", "2"])
            #expect(browser.content.statusText == "2 of 3 selected")
            browser.showAsColumns(nil)
            await settle { browser.content.statusText == "3 items" }
            #expect(browser.content.statusText == "3 items")
        }
    }

    // MARK: - Sidebar

    @Test("Clicking the selected container again goes back to its top")
    func reselect() async {
        await connected(["": [folder("a/")], "a/": [blob("a/1")]]) { browser in
            browser.content.location = BrowserLocation(container: "one", prefix: "a/")
            browser.sidebar.clickSelectedRow()
            #expect(browser.content.location == BrowserLocation(container: "one", prefix: ""))
        }
    }

    @Test("A favorite stays selected when it's renamed or moved")
    func favoriteStaysSelected() {
        let store = FavoritesStore.shared
        let favorites = ["a/", "b/"].map { Favorite(account: .s3(profile: "acct"), container: "one", prefix: $0) }
        favorites.forEach { store.add($0) }
        defer { store.favorites.filter { $0.account == .s3(profile: "acct") }.forEach { store.remove(id: $0.id) } }
        let sidebar = ContainerSidebarViewController()
        sidebar.loadViewIfNeeded()
        sidebar.select(favorite: favorites[0].id)
        #expect(sidebar.selectedPlace == "a")
        store.perform(.rename(favorites[0].id, to: "Alpha"), undo: nil)
        #expect(sidebar.selectedPlace == "Alpha")
        store.perform(.move(favorites[0].id, to: store.favorites.count), undo: nil)
        #expect(sidebar.selectedPlace == "Alpha")
    }

    @Test("The sidebar menu offers only what applies to the row")
    func sidebarMenu() {
        let account = ProviderAccount.s3(profile: "menu")
        let saved = Favorite(account: account, container: "one", prefix: "logs/")
        FavoritesStore.shared.add(saved)
        defer { FavoritesStore.shared.remove(id: saved.id) }
        let sidebar = ContainerSidebarViewController()
        sidebar.loadViewIfNeeded()
        sidebar.currentAccount = account
        sidebar.setContainers([StorageContainer(name: "one")])
        #expect(sidebar.menuTitles(forPlace: "logs") == ["Rename", "Remove from Sidebar"])
        #expect(sidebar.menuTitles(forPlace: "one") == ["Add to Sidebar"])
        #expect(sidebar.menuTitles(forPlace: "nowhere") == [])
    }

    @Test("Passing over a row restarts the wait to open it")
    func springLoading() {
        var opened: [Int] = []
        var spring = SpringLoadedRow()
        spring.canOpen = { $0 != 2 }
        spring.onOpen = { opened.append($0) }
        #expect(spring.options(over: 0) == .disabled)
        #expect(spring.options(over: 0) == .enabled)
        #expect(spring.options(over: 1) == .disabled)
        #expect(spring.options(over: 1) == .enabled)
        spring.open()
        _ = spring.options(over: 2)
        #expect(spring.options(over: 2) == .disabled)
        spring.open()
        spring.leave()
        spring.open()
        #expect(opened == [1])
    }

    // MARK: - Windows

    @Test("Return opens the saved place selected, and Connect otherwise")
    func welcomeReturn() {
        let saved = Favorite(account: .s3(profile: "acct"), container: "one", prefix: "")
        FavoritesStore.shared.add(saved)
        defer { FavoritesStore.shared.remove(id: saved.id) }
        let welcome = WelcomeWindowController()
        #expect(welcome.returnMeansConnect)
        welcome.select(row: 0)
        #expect(!welcome.returnMeansConnect)
        welcome.select(row: nil)
        #expect(welcome.returnMeansConnect)
    }

    @Test("Reconnect names the last account as it is now")
    func welcomeReconnect() {
        let account = StrataDefaults.lastAccount
        defer { StrataDefaults.lastAccount = account }
        StrataDefaults.lastAccount = nil
        let welcome = WelcomeWindowController()
        #expect(welcome.reconnectTitle == nil)
        StrataDefaults.lastAccount = .s3(profile: "later")
        welcome.refresh()
        #expect(welcome.reconnectTitle == "Reconnect to later")
    }

    @Test("Settings shows a setting changed somewhere else, and has no minimise button")
    func settingsRefresh() throws {
        let before = StrataDefaults.showWelcomeOnLaunch
        defer { StrataDefaults.showWelcomeOnLaunch = before }
        let settings = PreferencesWindowController()
        settings.switchPane("general")
        #expect(settings.window?.styleMask.contains(.miniaturizable) == false)
        @MainActor func checkbox(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "Show the Welcome window on launch" { return button }
            return view.subviews.lazy.compactMap(checkbox).first
        }
        let pane = try #require(settings.window?.contentViewController)
        let button = try #require(checkbox(in: pane.view))
        StrataDefaults.showWelcomeOnLaunch = button.state == .off
        let expected = button.state == .off ? NSControl.StateValue.on : .off
        pane.viewWillAppear()
        #expect(button.state == expected)
    }

    @Test("Changing Settings panes leaves the toolbar where it was")
    func settingsTopEdge() throws {
        let window = try #require(PreferencesWindowController().window)
        let controller = window.windowController as! PreferencesWindowController
        controller.switchPane("general")
        let (top, height) = (window.frame.maxY, window.frame.height)
        controller.switchPane("updates")
        #expect(window.frame.maxY == top)
        #expect(window.frame.height < height)
    }

    @Test("Every Settings pane shows all of itself", arguments: ["general", "accounts", "updates"])
    func settingsHeight(pane: String) throws {
        let before = StrataDefaults.preferencesPane
        defer { StrataDefaults.preferencesPane = before }
        let settings = PreferencesWindowController()
        for other in ["general", "accounts", "updates", pane] { settings.switchPane(other) }
        let view = try #require(settings.window?.contentView)
        view.layoutSubtreeIfNeeded()
        let content = try #require(view.subviews.first)
        #expect(content.frame.height > 100)
        #expect(abs(view.bounds.height - content.frame.height - 40) < 1)
    }

    @Test("A CLI path that leads nowhere says so, and what's used instead")
    func cliPath() {
        #expect(CLIPathStatus(typed: nil, found: "/x/az") == CLIPathStatus(typed: "/x/az", found: "/x/az"))
        #expect(CLIPathStatus(typed: "/nope", found: "/x/az").text == "There\u{2019}s no program at that path. Using /x/az instead.")
        #expect(CLIPathStatus(typed: "/nope", found: nil).isProblem)
        #expect(CLIPathStatus(typed: nil, found: nil).text == "Not found")
        #expect(!CLIPathStatus(typed: "~/az", found: NSHomeDirectory() + "/az").isProblem)
    }

    // MARK: - The bundle

    @Test("The app takes dropped files and folders, and stays out of Open With")
    func documentTypes() throws {
        let types = try #require(Bundle.main.infoDictionary?["CFBundleDocumentTypes"] as? [[String: Any]])
        #expect(types.first?["LSHandlerRank"] as? String == "None")
        #expect((types.first?["LSItemContentTypes"] as? [String])?.contains("public.folder") == true)
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSPrincipalClass") as? String == "NSApplication")
        #expect(Bundle.main.url(forResource: "Credits", withExtension: "rtf") != nil)
    }
}
