import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {

    private var browserWindowControllers: [BrowserWindowController] = []
    private var preferencesWindowController: PreferencesWindowController?
    private var welcomeWindowController: WelcomeWindowController?
    /// Held for the app's lifetime — NSMenu's delegate reference is weak.
    private let favoritesMenuController = FavoritesMenuController()
    let updateCoordinator = UpdateCoordinator()
    private let transferActivity = TransferActivityMonitor()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First, while nothing has the cache open. Not from the test host, which shares
        // the real app's folder.
        if !UpdateCoordinator.isRunningTests { LegacyResponseCache.remove() }
        NSApp.mainMenu = MainMenu.build(target: self, favoritesMenuDelegate: favoritesMenuController)
        openInitialWindow()
        NSApp.activate()
        updateCoordinator.start()
        transferActivity.start()
        UNUserNotificationCenter.current().delegate = self
        Task.detached(priority: .background) { PreviewCache.prune() }
    }

    private func openInitialWindow() {
        let session = UpdateCoordinator.isRunningTests ? nil : StrataDefaults.session
        let isAfterUpdate = StrataDefaults.isRelaunchingForUpdate
        StrataDefaults.isRelaunchingForUpdate = false
        switch LaunchPlan.decide(
            reconnectOnLaunch: StrataDefaults.reconnectOnLaunch || isAfterUpdate,
            lastAccount: StrataDefaults.lastAccount,
            showWelcomeOnLaunch: StrataDefaults.showWelcomeOnLaunch,
            session: session
        ) {
        case .restoreSession:
            restore(session?.sanitized() ?? BrowserSession(windows: []))
        case .welcome:
            showWelcomeWindow(nil)
        case .reconnectingBrowser, .emptyBrowser:
            // Same call either way: the browse surface reconnects on appearance when
            // the preference says to, so nothing extra is needed here.
            openBrowserWindow(sender: nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows && browserWindowControllers.isEmpty {
            openInitialWindow()
        }
        return true
    }

    /// Files dropped on the Dock icon go to the folder in the frontmost browser window.
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        frontmostBrowser().uploadFromDock(files)
    }

    private func frontmostBrowser() -> BrowserSplitViewController {
        let front = NSApp.orderedWindows.lazy.compactMap { $0.contentViewController as? BrowserSplitViewController }.first
        if let browser = front ?? browserWindowControllers.first?.browser {
            browser.view.window?.makeKeyAndOrderFront(nil)
            return browser
        }
        return openBrowserWindow(sender: nil).browser
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let queue = TransferQueue.shared
        if queue.hasActive, !updateCoordinator.isRelaunchingAnyway {
            let count = queue.activeCount
            let alert = NSAlert()
            alert.messageText = String(localized: "Quit Strata?")
            alert.informativeText = count == 1
                ? String(localized: "1 transfer in progress will be cancelled.")
                : String(localized: "\(count) transfers in progress will be cancelled.")
            // Destructive, so that Return (which ⌘Q's fingers are already near) doesn't
            // throw away an hour's upload.
            alert.addButton(withTitle: String(localized: "Quit")).hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        guard queue.hasUnfinishedUploads else { return .terminateNow }
        // Unfinished uploads may be holding S3 multipart uploads open; give aborting
        // them a few seconds rather than leaving their parts to be billed.
        Task { @MainActor in
            await queue.shutDown(timeout: .seconds(5))
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Actions wired from the main menu

    @objc func showPreferences(_ sender: Any?) {
        let controller = preferencesWindowController ?? PreferencesWindowController()
        preferencesWindowController = controller
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
    }

    @objc func newBrowserWindow(_ sender: Any?) {
        openBrowserWindow(sender: sender)
    }

    @objc func newBrowserTab(_ sender: Any?) {
        openBrowserWindow(sender: sender, asTab: true)
    }

    /// The tab bar's + button sends this up the responder chain; without it the
    /// button isn't shown.
    @objc func newWindowForTab(_ sender: Any?) {
        newBrowserTab(sender)
    }

    // MARK: - Commands with no browser window to take them

    // These share their names with the browser's own, which handles them first. They get
    // here when there's no browser window in front, and open one.

    @objc func connectStorageAccount(_ sender: Any?) {
        openBrowserWindow(sender: nil).browser.connectStorageAccount(sender)
    }

    @objc func goToFavoriteMenuItem(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID,
              let favorite = FavoritesStore.shared.favorite(withID: id) else { return }
        openBrowserWindow(sender: nil).browser.goToFavorite(favorite)
    }

    /// Window ▸ Transfers: shows the window, or closes it if it's already in front.
    @objc func showTransfers(_ sender: Any?) {
        TransfersWindowController.shared.toggle(sender)
    }

    /// The window in front with all its tabs, each asked in turn as Close would.
    @objc func closeWholeWindow(_ sender: Any?) {
        guard let window = NSApp.keyWindow else { return }
        (window.tabbedWindows ?? [window]).forEach { $0.performClose(sender) }
    }

    @objc func closeAllWindows(_ sender: Any?) {
        for window in NSApp.windows where (window.isVisible || window.isMiniaturized) && window.styleMask.contains(.closable) {
            window.performClose(sender)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(closeWholeWindow(_:)):
            return NSApp.keyWindow?.styleMask.contains(.closable) ?? false
        case #selector(closeAllWindows(_:)):
            return NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.closable) }
        case #selector(showTransfers(_:)):
            menuItem.state = TransfersWindowController.shared.window?.isVisible == true ? .on : .off
            return true
        case #selector(checkForUpdates(_:)):
            menuItem.title = updateCoordinator.notice?.menuTitle ?? String(localized: "Check for Updates\u{2026}")
            return updateCoordinator.canCheck
        default:
            return true
        }
    }

    // MARK: - Notifications

    /// Clicking a "transfers finished" notification opens the list it's about.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            NSApp.activate()
            TransfersWindowController.shared.show(nil)
        }
    }

    @objc func showStrataHelp(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/jonathankkizer/Strata#readme")!)
    }

    @objc func showReleaseNotes(_ sender: Any?) {
        ReleaseNotesWindowController.shared.show()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updateCoordinator.check()
    }

    @objc func showWelcomeWindow(_ sender: Any?) {
        let controller = welcomeWindowController ?? makeWelcomeWindowController()
        welcomeWindowController = controller
        controller.refresh()
        controller.showWindow(sender)
        controller.window?.makeKeyAndOrderFront(sender)
    }

    // MARK: - Private

    private func makeWelcomeWindowController() -> WelcomeWindowController {
        let controller = WelcomeWindowController()
        controller.onConnect = { [weak self] in
            guard let self else { return }
            // Straight into the picker in the new window — clicking "Connect…" already
            // said what the user wants; making them find the command again wouldn't.
            let browser = self.openBrowserWindow(sender: nil)
            browser.browser.connectStorageAccount(nil)
        }
        controller.onReconnect = { [weak self] account in
            self?.openBrowserWindow(sender: nil).browser.connect(account: account)
        }
        controller.onOpenFavorite = { [weak self] favorite in
            self?.openBrowserWindow(sender: nil).browser.goToFavorite(favorite)
        }
        return controller
    }

    // MARK: - Session

    /// Reopens the windows and tabs from last time, back to front so the frontmost
    /// ends up in front, each tab reconnecting to its own account and folder.
    private func restore(_ session: BrowserSession) {
        for saved in session.windows.reversed() {
            var tabWindows: [NSWindow] = []
            for tab in saved.tabs {
                let controller = makeBrowserWindowController()
                controller.browser.restore(tab)
                guard let window = controller.window else { continue }
                // A tab only connects when it's first brought forward; until then its
                // title is all there is to tell it from the others.
                window.title = tab.title
                if let first = tabWindows.first {
                    first.addTabbedWindow(window, ordered: .above)
                } else {
                    if let frame = saved.frame { window.setFrame(from: frame) }
                    controller.showWindow(nil)
                }
                tabWindows.append(window)
            }
            if saved.selectedTab < tabWindows.count {
                tabWindows[saved.selectedTab].makeKeyAndOrderFront(nil)
            }
        }
    }

    /// The browser windows as they are now: front to back, tabs in tab-bar order.
    private func captureSession() -> BrowserSession {
        var seen = Set<ObjectIdentifier>()
        var windows: [BrowserSession.Window] = []
        // `orderedWindows` leaves out minimised ones, which are no less open.
        let all = NSApp.orderedWindows + browserWindowControllers.compactMap(\.window)
        for window in all where window.contentViewController is BrowserSplitViewController {
            guard !seen.contains(ObjectIdentifier(window)) else { continue }
            let group = window.tabbedWindows ?? [window]
            group.forEach { seen.insert(ObjectIdentifier($0)) }
            var tabs: [BrowserSession.Tab] = []
            var selected = 0
            for tabWindow in group {
                guard let tab = (tabWindow.contentViewController as? BrowserSplitViewController)?.sessionTab else { continue }
                if tabWindow === window.tabGroup?.selectedWindow { selected = tabs.count }
                tabs.append(tab)
            }
            guard !tabs.isEmpty else { continue }
            windows.append(.init(tabs: tabs, selectedTab: selected, frame: window.frameDescriptor))
        }
        return BrowserSession(windows: windows)
    }

    private var sessionSave: DispatchWorkItem?

    /// Saves the session shortly after a change — every navigation would be a lot of
    /// writes, and quitting saves regardless. Saving as you go means a crash or a
    /// force-quit still reopens close to where you were.
    func scheduleSessionSave() {
        // The unit tests run inside the app; their windows aren't a session to keep.
        guard !UpdateCoordinator.isRunningTests else { return }
        sessionSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            StrataDefaults.session = self.captureSession()
        }
        sessionSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sessionSave?.cancel()
        guard !UpdateCoordinator.isRunningTests else { return }
        StrataDefaults.session = captureSession()
    }

    private func makeBrowserWindowController() -> BrowserWindowController {
        // The first open window owns the saved frame; the rest cascade off it.
        let controller = BrowserWindowController(isPrimary: browserWindowControllers.isEmpty)
        browserWindowControllers.append(controller)
        controller.onWindowClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.browserWindowControllers.removeAll { $0 === controller }
            self.scheduleSessionSave()
        }
        return controller
    }

    @discardableResult
    private func openBrowserWindow(sender: Any?, asTab: Bool = false) -> BrowserWindowController {
        let controller = makeBrowserWindowController()
        // The Welcome window is not a tabbing peer; tabbing onto it would be nonsense.
        if asTab, let keyWindow = NSApp.keyWindow,
           keyWindow.contentViewController is BrowserSplitViewController,
           let newWindow = controller.window {
            keyWindow.addTabbedWindow(newWindow, ordered: .above)
            newWindow.makeKeyAndOrderFront(sender)
        } else {
            controller.showWindow(sender)
        }
        return controller
    }
}
