import AppKit
import Foundation
import Testing
@testable import Strata

@MainActor
@Suite("Two panes", .serialized)
struct PaneTests {

    private func settle(until condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func browsing(columns: Bool = false, _ body: @MainActor (BrowserSplitViewController, MemoryProvider, MemoryProvider) async throws -> Void) async throws {
        let account = StrataDefaults.lastAccount, location = StrataDefaults.lastLocation, mode = StrataDefaults.browseMode
        let here = MemoryProvider(["one": ["a.txt": "1", "docs/b": "2"], "two": ["z": "9"]])
        let there = MemoryProvider(["far": ["c.txt": "3"]], name: "elsewhere", kind: .azureBlob)
        let browser = BrowserSplitViewController()
        browser.makeProvider = { $0 == there.account ? there : here }
        browser.answersQuestions = { _ in true }
        browser.loadViewIfNeeded()
        let window = NSWindow(contentViewController: browser)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1200, height: 700))
        columns ? browser.showAsColumns(nil) : browser.showAsList(nil)
        browser.connect(account: here.account, restoring: BrowserLocation(container: "one", prefix: ""))
        await settle { rows(browser.panes[0]) == ["a.txt", "docs/"] }
        try await body(browser, here, there)
        browser.cancelPendingWork()
        window.close()
        StrataDefaults.lastAccount = account
        StrataDefaults.lastLocation = location
        StrataDefaults.browseMode = mode
    }

    private func rows(_ pane: BrowserPane) -> [String] {
        pane.content.mode == .list ? pane.content.list.displayedObjects.map(\.key).sorted()
            : (pane.content.columns.rowCount(inColumnAt: 0) > 0 ? pane.content.columns.itemCount == 2 ? ["a.txt", "docs/"] : ["?"] : [])
    }

    /// Two panes, the second in another account.
    private func twoAccounts(_ browser: BrowserSplitViewController, _ there: MemoryProvider) async {
        browser.toggleSecondPane(nil)
        browser.connect(account: there.account)
        await settle { browser.panes[1].content.list.displayedObjects.map(\.key) == ["c.txt"] }
    }

    @Test("A second pane opens where the first is, active, half and half; closing it leaves the active one")
    func opens() async throws {
        try await browsing { browser, _, _ in
            let first = browser.activePane
            browser.toggleSecondPane(nil)
            #expect(browser.panes.count == 2 && browser.activePane === browser.panes[1])
            await settle { rows(browser.panes[1]) == ["a.txt", "docs/"] }
            #expect(rows(browser.panes[1]) == ["a.txt", "docs/"])
            browser.view.layoutSubtreeIfNeeded()
            let widths = browser.panes.map(\.content.view.frame.width)
            #expect(abs(widths[0] - widths[1]) < 3 && widths[0] >= 280)
            browser.activate(first)
            browser.toggleSecondPane(nil)
            #expect(browser.panes.count == 1 && browser.activePane === first && browser.content.standing == .alone)
        }
    }

    /// Loading isn't enough: a new pane once listed everything into a strip a few points
    /// tall. It took a real window on screen, in a folder, to show it.
    @Test("A second pane's rows get the pane's height, in either view", arguments: [BrowseMode.list, .columns])
    func fillsPane(mode: BrowseMode) async throws {
        let account = StrataDefaults.lastAccount, location = StrataDefaults.lastLocation, saved = StrataDefaults.browseMode
        let store = MemoryProvider(["one": ["docs/deep/a.txt": "1", "docs/deep/b.txt": "2"]])
        let controller = BrowserWindowController(isPrimary: false)
        let browser = controller.browser, window = try #require(controller.window)
        browser.makeProvider = { _ in store }
        window.setContentSize(NSSize(width: 1300, height: 700))
        controller.showWindow(nil)
        mode == .columns ? browser.showAsColumns(nil) : browser.showAsList(nil)
        func loaded(_ pane: BrowserPane) -> Bool {
            mode == .columns ? pane.content.columns.openColumnLocations.count == 3 && pane.content.columns.itemCount == 2
                : pane.content.list.displayedObjects.count == 2
        }
        browser.connect(account: store.account, restoring: BrowserLocation(container: "one", prefix: "docs/deep/"))
        await settle { loaded(browser.panes[0]) }
        browser.toggleSecondPane(nil)
        await settle { loaded(browser.panes[1]) }
        window.layoutIfNeeded()
        for pane in browser.panes {
            let surface = mode == .columns ? pane.content.columns.view : pane.content.list.view
            #expect(loaded(pane) && surface.frame.height > pane.content.view.frame.height - 120)
            #expect(!pane.content.header.isHidden && pane.content.header.name == "acct")
        }
        browser.cancelPendingWork()
        window.close()
        StrataDefaults.lastAccount = account
        StrataDefaults.lastLocation = location
        StrataDefaults.browseMode = saved
    }

    @Test("Each pane's close button closes that pane, active or not", arguments: [0, 1])
    func closeButton(index: Int) async throws {
        try await browsing { browser, _, _ in
            browser.toggleSecondPane(nil)
            await settle { rows(browser.panes[1]) == ["a.txt", "docs/"] }
            let kept = browser.panes[1 - index]
            browser.panes[index].content.header.closeButton.performClick(nil)
            #expect(browser.panes.count == 1 && browser.activePane === kept)
            #expect(kept.content.standing == .alone && kept.content.header.isHidden)
            browser.view.layoutSubtreeIfNeeded()
            #expect(kept.content.view.frame.width >= 400 && rows(kept) == ["a.txt", "docs/"])
        }
    }

    @Test("The sidebar, title and Back follow the active pane")
    func follows() async throws {
        try await browsing { browser, here, there in
            await twoAccounts(browser, there)
            #expect(browser.sidebar.containers.map(\.name) == ["far"] && browser.sidebar.selectedPlace == "far")
            #expect(browser.view.window?.subtitle.contains("elsewhere") == true)
            #expect(rows(browser.panes[0]) == ["a.txt", "docs/"])   // the other hasn't moved

            browser.switchPane(nil)
            #expect(browser.sidebar.containers.map(\.name) == ["one", "two"] && browser.sidebar.selectedPlace == "one")
            #expect(browser.sidebar.currentAccount == here.account && browser.view.window?.title == "one")
            #expect(StrataDefaults.lastAccount == here.account && StrataDefaults.lastLocation?.container == "one")

            browser.content.location = BrowserLocation(container: "one", prefix: "docs/")
            @MainActor func canGoBack() -> Bool { browser.validateUserInterfaceItem(NSMenuItem(title: "", action: #selector(BrowserSplitViewController.goBack(_:)), keyEquivalent: "")) }
            #expect(canGoBack())
            browser.switchPane(nil)
            #expect(!canGoBack())
            browser.sidebar.select(StorageContainer(name: "far"))
            #expect(browser.panes[0].content.location?.prefix == "docs/")
        }
    }

    @Test("The pane with the keyboard is the active one")
    func focus() async throws {
        try await browsing { browser, _, there in
            await twoAccounts(browser, there)
            #expect(browser.panes[0].content.list.focus())
            #expect(browser.activePane === browser.panes[0])
            #expect(browser.panes[0].content.standing == .active && browser.panes[1].content.standing == .inactive)
        }
    }

    /// The one that matters: a right-click doesn't move the keyboard, and Delete must be
    /// about what was right-clicked.
    @Test("Opening a pane's context menu makes it the active one, keyboard and all", arguments: [false, true])
    func contextMenu(columns: Bool) async throws {
        try await browsing(columns: columns) { browser, _, _ in
            browser.toggleSecondPane(nil)
            await settle { rows(browser.panes[1]) == ["a.txt", "docs/"] }
            #expect(browser.activePane === browser.panes[1])
            let content = browser.panes[0].content
            let menu = BrowseContextMenu(for: columns ? content.columns.view : content.list.view, prepare: {}, whileActing: { $0() })
            menu.menuNeedsUpdate(menu.menu)
            #expect(browser.activePane === browser.panes[0])
            let focused = try #require(browser.view.window?.firstResponder as? NSView)
            #expect(focused.isDescendant(of: content.view))
        }
    }

    @Test("Copy to Other Pane copies there, across accounts, and only the other pane's list changes")
    func copyAcross() async throws {
        try await browsing { browser, here, there in
            await twoAccounts(browser, there)
            browser.switchPane(nil)
            browser.content.list.select(keys: ["docs/"])
            browser.copyToOtherPane(nil)
            await settle { browser.panes[1].content.list.displayedObjects.map(\.key).contains("docs/") }
            #expect(there.keys("far") == ["c.txt", "docs/b"] && here.keys("one") == ["a.txt", "docs/b"])
            #expect(browser.panes[1].content.list.displayedObjects.map(\.key).contains("docs/"))
        }
    }

    @Test("A drop on the pane that isn't active goes into that pane's account")
    func dropOnInactive() async throws {
        try await browsing { browser, here, there in
            await twoAccounts(browser, there)
            browser.switchPane(nil)
            browser.panes[1].content.onDropObjects?([ObjectDrag(account: here.account, container: "one", object: StorageObject(key: "a.txt", size: 1))], BrowserLocation(container: "far", prefix: "in/"))
            await settle { there.text("far", "in/a.txt") != nil }
            #expect(there.text("far", "in/a.txt") == "1" && !here.keys("one").contains("in/a.txt"))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pane-\(UUID().uuidString).txt")
            try Data("up".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            browser.panes[1].content.onDropFiles?([file], BrowserLocation(container: "far", prefix: ""))
            await settle { there.text("far", file.lastPathComponent) != nil }
            #expect(there.text("far", file.lastPathComponent) == "up")
        }
    }

    @Test("An account that answers after its pane stopped being active fills only that pane")
    func lateAnswer() async throws {
        try await browsing { browser, _, there in
            browser.toggleSecondPane(nil)
            browser.connect(account: there.account)
            browser.switchPane(nil)
            await settle { browser.panes[1].content.list.displayedObjects.map(\.key) == ["c.txt"] }
            #expect(browser.panes[1].content.list.displayedObjects.map(\.key) == ["c.txt"])
            #expect(browser.sidebar.containers.map(\.name) == ["one", "two"] && browser.sidebar.selectedPlace == "one")
        }
    }

    @Test("Both panes are saved and reopened, and older sessions still load")
    func session() async throws {
        try await browsing { browser, here, there in
            await twoAccounts(browser, there)
            let tab = try #require(browser.sessionTab)
            #expect(tab.account == here.account && tab.second?.account == there.account && tab.second?.container == "far")

            let other = BrowserSplitViewController()
            other.makeProvider = browser.makeProvider
            other.restore(tab)
            let window = NSWindow(contentViewController: other)
            window.isReleasedWhenClosed = false
            other.viewDidAppear()
            await settle { other.panes.count == 2 && rows(other.panes[0]).count == 2 && other.panes[1].content.list.displayedObjects.count == 1 }
            #expect(other.sessionTab == tab)
            other.cancelPendingWork()
            window.close()
        }
        let data = try JSONEncoder().encode(BrowserSession.Tab(account: .s3(profile: "a"), container: nil, prefix: "", mode: 0))
        #expect(!String(decoding: data, as: UTF8.self).contains("second"))
        #expect(try JSONDecoder().decode(BrowserSession.Tab.self, from: data).second == nil)
    }
}
