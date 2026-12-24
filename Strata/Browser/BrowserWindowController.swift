import AppKit

/// The main browser window. Programmatic NSWindow with autosaved frame (state
/// restoration), native tabbing, a unified toolbar, and a source-list + object-list
/// split view as its content.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSUserInterfaceValidations, NSSearchFieldDelegate {

    var onWindowClose: (() -> Void)?

    /// The browse surface this window hosts. Exposed so a caller that just opened a
    /// window can send it somewhere — the Welcome window's buttons, for instance —
    /// without going through the responder chain before the window is even key.
    var browser: BrowserSplitViewController { splitViewController }

    private let splitViewController = BrowserSplitViewController()
    private let transfersButton = TransfersToolbarButton(frame: NSRect(x: 0, y: 0, width: 40, height: 24))
    private lazy var transfersPopover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = TransfersViewController(mode: .popover)
        return popover
    }()

    private enum ToolbarID {
        static let history = NSToolbarItem.Identifier("history")
        static let connect = NSToolbarItem.Identifier("connect")
        static let refresh = NSToolbarItem.Identifier("refresh")
        static let upload = NSToolbarItem.Identifier("upload")
        static let download = NSToolbarItem.Identifier("download")
        static let delete = NSToolbarItem.Identifier("delete")
        static let viewMode = NSToolbarItem.Identifier("viewMode")
        static let inspector = NSToolbarItem.Identifier("inspector")
        static let transfers = NSToolbarItem.Identifier("transfers")
        static let search = NSToolbarItem.Identifier("search")
    }

    private lazy var searchItem: NSSearchToolbarItem = {
        let item = NSSearchToolbarItem(itemIdentifier: ToolbarID.search)
        item.label = String(localized: "Find")
        item.toolTip = String(localized: "Show only items whose names contain this text")
        item.searchField.placeholderString = String(localized: "Find in Folder")
        item.searchField.sendsSearchStringImmediately = true
        item.searchField.delegate = self
        item.searchField.target = self
        item.searchField.action = #selector(searchChanged(_:))
        return item
    }()

    private static let frameAutosaveName = "StrataBrowserWindow"

    /// Where the next window's top-left goes. AppKit's cascade chain: passing
    /// `.zero` leaves the first window where it is and seeds the chain from it.
    private static var nextCascadePoint: NSPoint?

    /// - Parameter isPrimary: whether this window owns the saved frame. Only one
    ///   window may — otherwise every window writes over the same autosave entry and
    ///   they all reopen stacked on top of each other.
    convenience init(isPrimary: Bool) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Strata"
        // Strata reopens its windows itself (see BrowserSession); AppKit's own
        // restoration would have no way to rebuild them and would only get in the way.
        window.isRestorable = false
        window.tabbingMode = .automatic
        window.tabbingIdentifier = "StrataBrowser"
        window.minSize = NSSize(width: 720, height: 480)

        self.init(window: window)

        window.delegate = self
        // Only the first window reopens where you left off; ⌘N gives a fresh view of
        // the account rather than a duplicate of the same folder.
        splitViewController.restoresLastLocation = isPrimary
        window.contentViewController = splitViewController
        configureToolbar(for: window)
        observeTransferQueue()
        observeUpdates()
        Self.configure(splitViewController.browseModeControl)
        splitViewController.onFilterChange = { [weak self] text in
            self?.searchItem.searchField.stringValue = text
        }

        // Every window adopts the remembered size; only the primary keeps writing
        // it back. Additional windows then cascade down-right like Finder's.
        if !window.setFrameUsingName(Self.frameAutosaveName) { window.center() }
        if isPrimary, StrataDefaults.autosavesLayout { window.setFrameAutosaveName(Self.frameAutosaveName) }
        Self.nextCascadePoint = window.cascadeTopLeft(from: Self.nextCascadePoint ?? .zero)

        // The toolbar's tracking separator is bound to a split view divider, but the
        // three lines above are what finally settle the window's size — and the split
        // view restores its autosaved divider positions during layout. Configuring the
        // toolbar earlier meant the titlebar's regions were first computed against a
        // placeholder frame, and nothing invalidated them until a divider was dragged.
        // Laying out here gives them the real geometry the first time.
        splitViewController.view.layoutSubtreeIfNeeded()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) { (NSApp.delegate as? AppDelegate)?.scheduleSessionSave() }
    func windowDidEndLiveResize(_ notification: Notification) { (NSApp.delegate as? AppDelegate)?.scheduleSessionSave() }

    func windowWillClose(_ notification: Notification) {
        splitViewController.cancelPendingWork()
        onWindowClose?()
    }

    // MARK: - Updates

    /// Says there's an update, or something new, at the end of the title bar: the only
    /// place Strata brings it up by itself.
    private(set) lazy var updateButton: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(openUpdateNotice(_:)))
        button.bezelStyle = .push
        button.borderShape = .capsule
        button.bezelColor = .controlAccentColor
        return button
    }()

    private lazy var updateAccessory: NSTitlebarAccessoryViewController = {
        let controller = NSTitlebarAccessoryViewController()
        // `.trailing` would be outside the toolbar's end, and in a unified toolbar that's
        // nowhere.
        controller.layoutAttribute = .right
        controller.view = NSView()
        updateButton.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(updateButton)
        NSLayoutConstraint.activate([
            updateButton.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor),
            updateButton.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 4),
            updateButton.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -12),
        ])
        return controller
    }()

    private func observeUpdates() {
        NotificationCenter.default.addObserver(self, selector: #selector(updateNoticeChanged), name: .updateNoticeDidChange, object: nil)
        updateNoticeChanged()
    }

    @objc private func updateNoticeChanged() { show((NSApp.delegate as? AppDelegate)?.updateCoordinator.notice) }

    func show(_ notice: UpdateNotice?) {
        guard let notice else { return updateAccessory.removeFromParent() }
        updateButton.title = notice.title
        updateButton.toolTip = notice.toolTip
        updateButton.setAccessibilityHelp(notice.toolTip)
        // The title bar decides the height.
        updateAccessory.view.setFrameSize(NSSize(width: updateAccessory.view.fittingSize.width, height: updateAccessory.view.frame.height))
        if updateAccessory.parent == nil { window?.addTitlebarAccessoryViewController(updateAccessory) }
    }

    @objc private func openUpdateNotice(_ sender: Any?) { (NSApp.delegate as? AppDelegate)?.updateCoordinator.openNotice() }

    // MARK: - Transfer queue

    private func observeTransferQueue() {
        transfersButton.target = self
        transfersButton.action = #selector(toggleTransfers(_:))

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(updateTransfersButton), name: .transferQueueDidChange, object: nil)
        center.addObserver(self, selector: #selector(updateTransfersButton), name: .transferQueueProgress, object: nil)
        center.addObserver(self, selector: #selector(revealTransfers), name: .transferQueueDidEnqueue, object: nil)
        updateTransfersButton()
    }

    @objc private func updateTransfersButton() {
        let queue = TransferQueue.shared
        transfersButton.update(active: queue.hasActive, fraction: queue.aggregateFraction)
    }

    @objc private func toggleTransfers(_ sender: Any?) {
        if transfersPopover.isShown {
            transfersPopover.performClose(sender)
        } else if !showTransfersPopover() {
            TransfersWindowController.shared.show(sender)
        }
    }

    /// Shows the popover from the Transfers toolbar item, or returns false when there is
    /// nowhere to show it from. The item may have been customised away and the toolbar
    /// may be hidden; anchoring a popover to a view in no window raises an exception.
    /// Anchored to the item rather than its button, so AppKit finds the right spot when
    /// the item has been pushed into the overflow menu.
    @discardableResult
    private func showTransfersPopover() -> Bool {
        guard let window, window.isVisible, let toolbar = window.toolbar, toolbar.isVisible,
              let item = toolbar.items.first(where: { $0.itemIdentifier == ToolbarID.transfers }) else { return false }
        transfersPopover.show(relativeTo: item)
        return true
    }

    /// Reveal the queue when the key window's browser enqueues uploads.
    @objc private func revealTransfers() {
        // The Transfers window already shows them; a popover on top would be noise.
        guard window?.isKeyWindow == true, !transfersPopover.isShown,
              TransfersWindowController.shared.window?.isVisible != true else { return }
        showTransfersPopover()
    }

    private func configureToolbar(for window: NSWindow) {
        let toolbar = NSToolbar(identifier: "StrataBrowserToolbar.v1")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = StrataDefaults.autosavesLayout
        window.toolbar = toolbar
        // A toolbar saved before there were Back and Forward buttons gets them once.
        if !StrataDefaults.hasAddedHistoryButtons {
            StrataDefaults.hasAddedHistoryButtons = true
            if !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.history }) {
                let separator = toolbar.items.firstIndex { $0.itemIdentifier == .sidebarTrackingSeparator }
                toolbar.insertItem(withItemIdentifier: ToolbarID.history, at: separator.map { $0 + 1 } ?? 0)
            }
        }
        window.toolbarStyle = .unified
    }

    // MARK: - Find

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        // Nothing to find in until a folder is open.
        if item.action == #selector(focusSearch(_:)) { return splitViewController.content.location != nil }
        return true
    }

    /// Down Arrow in the Find field goes to the results, as in the Finder.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchItem.searchField, selector == #selector(NSResponder.moveDown(_:)) else { return false }
        return splitViewController.content.focusResults()
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        splitViewController.content.filterText = sender.stringValue
    }

    /// Edit ▸ Find ▸ Find… (⌘F). A toolbar customised before Find existed won't have
    /// the field, so it's put back rather than ⌘F doing nothing.
    @objc func focusSearch(_ sender: Any?) {
        guard let toolbar = window?.toolbar else { return }
        if !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.search }) {
            let before = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.inspector } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: ToolbarID.search, at: before)
        }
        toolbar.isVisible = true
        searchItem.beginSearchInteraction()
    }

    // MARK: - NSToolbarDelegate

    private static func configure(_ control: NSSegmentedControl) {
        control.setAccessibilityLabel(String(localized: "Browse layout"))
        control.setToolTip(String(localized: "View as List"), forSegment: BrowseMode.list.rawValue)
        control.setToolTip(String(localized: "View as Columns"), forSegment: BrowseMode.columns.rawValue)
    }

    /// What the view switcher becomes in the overflow menu.
    private func viewModeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "View"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: String(localized: "View"))
        menu.addItem(withTitle: String(localized: "as List"), action: #selector(BrowserSplitViewController.showAsList(_:)), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "as Columns"), action: #selector(BrowserSplitViewController.showAsColumns(_:)), keyEquivalent: "")
        menu.items.forEach { $0.target = splitViewController }
        item.submenu = menu
        return item
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, ToolbarID.history, ToolbarID.viewMode, ToolbarID.connect, ToolbarID.upload, ToolbarID.download, ToolbarID.refresh, .flexibleSpace, ToolbarID.transfers, ToolbarID.search, ToolbarID.inspector]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, ToolbarID.history, ToolbarID.viewMode, ToolbarID.connect, ToolbarID.upload, ToolbarID.download, ToolbarID.delete, ToolbarID.refresh, ToolbarID.transfers, ToolbarID.search, ToolbarID.inspector, .flexibleSpace, .space]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case .sidebarTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(
                identifier: .sidebarTrackingSeparator,
                splitView: splitViewController.splitView,
                dividerIndex: 0
            )
        case ToolbarID.history:
            let group = NSToolbarItemGroup(
                itemIdentifier: itemIdentifier,
                images: ["chevron.backward", "chevron.forward"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil) ?? NSImage() },
                selectionMode: .momentary,
                labels: [String(localized: "Back"), String(localized: "Forward")],
                target: splitViewController,
                action: #selector(BrowserSplitViewController.navigateHistory(_:))
            )
            group.label = String(localized: "Back/Forward")
            group.isNavigational = true
            // The overflow menu has no segments to click.
            let menu = NSMenu(title: String(localized: "Back/Forward"))
            menu.addItem(withTitle: String(localized: "Back"), action: #selector(BrowserSplitViewController.goBack(_:)), keyEquivalent: "")
            menu.addItem(withTitle: String(localized: "Forward"), action: #selector(BrowserSplitViewController.goForward(_:)), keyEquivalent: "")
            menu.items.forEach { $0.target = splitViewController }
            let menuItem = NSMenuItem(title: String(localized: "Back/Forward"), action: nil, keyEquivalent: "")
            menuItem.submenu = menu
            group.menuFormRepresentation = menuItem
            group.subitems[0].toolTip = String(localized: "See folders you viewed previously")
            group.subitems[1].toolTip = String(localized: "See folders you viewed next")
            return group
        case ToolbarID.connect:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Connect"),
                toolTip: String(localized: "Connect to a storage account"),
                symbol: "externaldrive.badge.plus",
                action: #selector(BrowserSplitViewController.connectStorageAccount(_:))
            )
        case ToolbarID.refresh:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Refresh"),
                toolTip: String(localized: "Check this folder for changes"),
                symbol: "arrow.clockwise",
                action: #selector(BrowserSplitViewController.refreshListing(_:))
            )
        case ToolbarID.upload:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Upload"),
                toolTip: String(localized: "Upload files to this folder"),
                symbol: "arrow.up.doc",
                action: #selector(BrowserSplitViewController.uploadFiles(_:))
            )
        case ToolbarID.download:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Download"),
                toolTip: String(localized: "Download the selected items"),
                symbol: "arrow.down.doc",
                action: #selector(BrowserSplitViewController.downloadSelection(_:))
            )
        case ToolbarID.delete:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Delete"),
                toolTip: String(localized: "Delete the selected items"),
                symbol: "trash",
                action: #selector(BrowserSplitViewController.deleteSelection(_:))
            )
        case ToolbarID.inspector:
            return toolbarButton(
                id: itemIdentifier,
                label: String(localized: "Inspector"),
                toolTip: String(localized: "Show or hide details about the selected items"),
                symbol: "sidebar.trailing",
                action: #selector(BrowserSplitViewController.toggleObjectInspector(_:))
            )
        case ToolbarID.viewMode:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "View")
            item.toolTip = String(localized: "Switch between List and Columns")
            // `flag` is false when the customisation palette wants something to show. A
            // view lives in one place at a time, so giving the palette the live control
            // would take it out of the window's own toolbar.
            item.view = flag ? splitViewController.browseModeControl : BrowserSplitViewController.makeBrowseModeControl()
            item.menuFormRepresentation = viewModeMenuItem()
            return item
        case ToolbarID.search:
            guard flag else {
                let item = NSSearchToolbarItem(itemIdentifier: itemIdentifier)
                item.label = String(localized: "Find")
                return item
            }
            return searchItem
        case ToolbarID.transfers:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "Transfers")
            item.toolTip = String(localized: "Show uploads and downloads")
            item.view = flag ? transfersButton : TransfersToolbarButton(frame: transfersButton.frame)
            let menuItem = NSMenuItem(title: String(localized: "Transfers"), action: #selector(toggleTransfers(_:)), keyEquivalent: "")
            menuItem.target = self
            item.menuFormRepresentation = menuItem
            return item
        default:
            return nil
        }
    }

    private func toolbarButton(id: NSToolbarItem.Identifier, label: String, toolTip: String, symbol: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.toolTip = toolTip
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.isBordered = true
        item.target = splitViewController
        item.action = action
        return item
    }
}
