import AppKit

/// The right-click menu both browse views share: the same commands as the menu bar, with
/// the same names, checked by the same code.
///
/// Each item runs through here rather than going straight up the responder chain, because
/// a right-click in Columns acts on the row clicked without selecting it. `whileActing`
/// tells the view to report that row as the selection for exactly as long as the command
/// takes to read it — a call with a beginning and an end. Working it out from when the menu
/// closed would depend on whether AppKit sends the action before or after, and being wrong
/// about that points Delete at something else.
@MainActor
final class BrowseContextMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {

    let menu = NSMenu()

    /// Called as the menu opens, to work out what it's about.
    private let prepare: () -> Void
    /// Runs its argument with the view reporting what the menu is about as its selection.
    private let whileActing: (() -> Void) -> Void
    /// Where commands start looking for somebody to carry them out.
    private weak var view: NSView?

    init(for view: NSView, prepare: @escaping () -> Void, whileActing: @escaping (() -> Void) -> Void) {
        self.view = view
        self.prepare = prepare
        self.whileActing = whileActing
        super.init()
        menu.delegate = self
        // Quick Look and Download first, as the main thing to do with a file. Delete has a
        // section to itself: it's the one that takes something away.
        add(String(localized: "Open"), #selector(BrowserSplitViewController.openSelection(_:)))
        add(String(localized: "Quick Look"), #selector(BrowserSplitViewController.toggleQuickLook(_:)))
        add(String(localized: "Download"), #selector(BrowserSplitViewController.downloadSelection(_:)))
        add(String(localized: "Download To\u{2026}"), #selector(BrowserSplitViewController.downloadSelectionTo(_:)))
        menu.addItem(.separator())
        add(String(localized: "New Folder\u{2026}"), #selector(BrowserSplitViewController.newFolder(_:)))
        add(String(localized: "Rename"), #selector(BrowserSplitViewController.renameSelection(_:)))
        menu.addItem(.separator())
        add(String(localized: "Delete\u{2026}"), #selector(BrowserSplitViewController.deleteSelection(_:)))
        menu.addItem(.separator())
        add(String(localized: "Copy"), #selector(NSText.copy(_:)))
        add(String(localized: "Paste"), #selector(NSText.paste(_:)))
        add(String(localized: "Copy Name"), #selector(BrowserSplitViewController.copySelectionName(_:)))
        add(String(localized: "Copy Path"), #selector(BrowserSplitViewController.copySelectionPath(_:)))
        add(String(localized: "Copy URL"), #selector(BrowserSplitViewController.copySelectionURL(_:)))
        let links = NSMenu()
        for (title, seconds) in BrowserSplitViewController.linkDurations {
            add(title, #selector(BrowserSplitViewController.copyTemporaryLink(_:)), to: links).tag = seconds
        }
        menu.addItem(withTitle: String(localized: "Copy Temporary Link"), action: nil, keyEquivalent: "").submenu = links
        menu.addItem(.separator())
        add(String(localized: "Add to Sidebar"), #selector(BrowserSplitViewController.addToSidebar(_:)))
        menu.addItem(.separator())
        menu.addItem(SortMenu.makeItem(shortcuts: false))
        menu.addItem(.separator())
        add(String(localized: "Show Inspector"), #selector(BrowserSplitViewController.toggleObjectInspector(_:)))
    }

    @discardableResult
    private func add(_ title: String, _ command: Selector, to other: NSMenu? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(choose(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = NSStringFromSelector(command)
        (other ?? menu).addItem(item)
        return item
    }

    private func command(of item: NSMenuItem) -> Selector? {
        (item.representedObject as? String).map(NSSelectorFromString)
    }

    /// The first object up the responder chain from the view that knows the command. Starts
    /// from the view rather than the first responder, which a right-click doesn't move.
    private func handler(for command: Selector) -> NSResponder? {
        var responder: NSResponder? = view
        while let candidate = responder, !candidate.responds(to: command) { responder = candidate.nextResponder }
        return responder
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        activatePane()
        prepare()
    }

    /// Commands are about the active pane, and a right-click alone doesn't make its pane
    /// active the way a click does. Without this, Delete could be about the other one.
    private func activatePane() {
        var responder: NSResponder? = view
        while let candidate = responder {
            if let content = candidate as? BrowserContentViewController { return content.onActivate?() ?? () }
            responder = candidate.nextResponder
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let command = command(of: menuItem), let handler = handler(for: command) else { return false }
        // Checked as the menu bar's own item, which may also rename it ("Hide Inspector").
        let stand = NSMenuItem(title: menuItem.title, action: command, keyEquivalent: "")
        var isValid = true
        whileActing { isValid = (handler as? any NSUserInterfaceValidations)?.validateUserInterfaceItem(stand) ?? true }
        menuItem.title = stand.title
        return isValid
    }

    @objc func choose(_ sender: NSMenuItem) {
        guard let command = command(of: sender), let handler = handler(for: command) else { return }
        activatePane()
        whileActing { NSApp.sendAction(command, to: handler, from: sender) }
    }
}
