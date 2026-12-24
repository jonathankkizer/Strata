import AppKit

/// Builds the app's menu bar programmatically. AppKit menu validation flows
/// through the responder chain, so most items target `nil` (first responder)
/// and use standard AppKit selectors; app-specific items target the delegate.
@MainActor
enum MainMenu {

    static func build(target: AppDelegate, favoritesMenuDelegate: any NSMenuDelegate) -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(appMenuItem(target: target))
        mainMenu.addItem(fileMenuItem(target: target))
        mainMenu.addItem(editMenuItem())
        mainMenu.addItem(viewMenuItem())
        mainMenu.addItem(goMenuItem(favoritesMenuDelegate: favoritesMenuDelegate))
        mainMenu.addItem(windowMenuItem(target: target))
        mainMenu.addItem(helpMenuItem())
        return mainMenu
    }

    private static func submenu(_ title: String, _ build: (NSMenu) -> Void) -> NSMenuItem {
        let item = NSMenuItem()
        let menu = NSMenu(title: title)
        build(menu)
        item.submenu = menu
        return item
    }

    private static func appMenuItem(target: AppDelegate) -> NSMenuItem {
        submenu("Strata") { menu in
            menu.addItem(withTitle: String(localized: "About Strata"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
            // Directly under About, which is where every Mac app that checks for its
            // own updates puts this (and where Sparkle's own menu item goes).
            let checkForUpdates = menu.addItem(
                withTitle: String(localized: "Check for Updates\u{2026}"),
                action: #selector(AppDelegate.checkForUpdates(_:)),
                keyEquivalent: ""
            )
            checkForUpdates.target = target
            menu.addItem(.separator())
            let settings = menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(AppDelegate.showPreferences(_:)), keyEquivalent: ",")
            settings.target = target
            menu.addItem(.separator())
            // Standard App-menu Services submenu; AppKit populates it from the
            // system's registered services for whatever is on the pasteboard.
            let services = menu.addItem(withTitle: String(localized: "Services"), action: nil, keyEquivalent: "")
            let servicesMenu = NSMenu(title: String(localized: "Services"))
            services.submenu = servicesMenu
            NSApp.servicesMenu = servicesMenu
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Hide Strata"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
            let hideOthers = menu.addItem(withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            hideOthers.keyEquivalentModifierMask = [.command, .option]
            menu.addItem(withTitle: String(localized: "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Quit Strata"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        }
    }

    private static func fileMenuItem(target: AppDelegate) -> NSMenuItem {
        submenu(String(localized: "File")) { menu in
            let newWindow = menu.addItem(withTitle: String(localized: "New Window"), action: #selector(AppDelegate.newBrowserWindow(_:)), keyEquivalent: "n")
            newWindow.target = target
            let newTab = menu.addItem(withTitle: String(localized: "New Tab"), action: #selector(AppDelegate.newBrowserTab(_:)), keyEquivalent: "t")
            newTab.target = target
            let newFolder = menu.addItem(withTitle: String(localized: "New Folder\u{2026}"), action: #selector(BrowserSplitViewController.newFolder(_:)), keyEquivalent: "n")
            newFolder.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(.separator())
            // Finder convention: ⌘O opens (descends into) the selected folder.
            menu.addItem(withTitle: String(localized: "Open"), action: #selector(BrowserSplitViewController.openSelection(_:)), keyEquivalent: "o")
            // Finder's Quick Look shortcut. Space does the same thing from the
            // browse surfaces; the menu item is what makes it discoverable.
            menu.addItem(withTitle: String(localized: "Quick Look"), action: #selector(BrowserSplitViewController.toggleQuickLook(_:)), keyEquivalent: "y")
            // Return does this in the browser; as a menu shortcut it would be taken from
            // every sheet and text field.
            menu.addItem(withTitle: String(localized: "Rename"), action: #selector(BrowserSplitViewController.renameSelection(_:)), keyEquivalent: "")
            menu.addItem(withTitle: String(localized: "Copy to Other Pane"), action: #selector(BrowserSplitViewController.copyToOtherPane(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            // Targets nil so it routes through the responder chain to the key
            // window's BrowserSplitViewController. Cmd+K mirrors Finder's
            // "Connect to Server".
            // Finder's command, shortcut, and placement for saving a place.
            let addToSidebar = menu.addItem(withTitle: String(localized: "Add to Sidebar"), action: #selector(BrowserSplitViewController.addToSidebar(_:)), keyEquivalent: "t")
            addToSidebar.keyEquivalentModifierMask = [.command, .control]
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Upload…"), action: #selector(BrowserSplitViewController.uploadFiles(_:)), keyEquivalent: "u")
            // Safari's pairing: plain Download goes to the download folder, the
            // "To…" variant always asks. ⌘D is free here — there is nothing to
            // duplicate, which is what Finder spends it on.
            menu.addItem(withTitle: String(localized: "Download"), action: #selector(BrowserSplitViewController.downloadSelection(_:)), keyEquivalent: "d")
            let downloadTo = menu.addItem(withTitle: String(localized: "Download To…"), action: #selector(BrowserSplitViewController.downloadSelectionTo(_:)), keyEquivalent: "d")
            downloadTo.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(.separator())
            // Finder's shortcut for Move to Trash, on the command that is as close as
            // object storage gets. Named "Delete…" rather than "Move to Trash" because
            // there is no Trash to move it to, and the ellipsis promises the
            // confirmation sheet that says whether it can be undone.
            let delete = menu.addItem(withTitle: String(localized: "Delete…"), action: #selector(BrowserSplitViewController.deleteSelection(_:)), keyEquivalent: "\u{8}")
            delete.keyEquivalentModifierMask = [.command]
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
            // Finder's: hold Option and Close becomes Close All.
            let closeAll = menu.addItem(withTitle: String(localized: "Close All"), action: #selector(AppDelegate.closeAllWindows(_:)), keyEquivalent: "w")
            closeAll.keyEquivalentModifierMask = [.command, .option]
            closeAll.isAlternate = true
            closeAll.target = target
            // Close is one tab; this is the window with all of them.
            let closeWindow = menu.addItem(withTitle: String(localized: "Close Window"), action: #selector(AppDelegate.closeWholeWindow(_:)), keyEquivalent: "w")
            closeWindow.keyEquivalentModifierMask = [.command, .shift]
            closeWindow.target = target
        }
    }

    private static func editMenuItem() -> NSMenuItem {
        submenu(String(localized: "Edit")) { menu in
            menu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
            let redo = menu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
            redo.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
            menu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            menu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
            menu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Copy Name"), action: #selector(BrowserSplitViewController.copySelectionName(_:)), keyEquivalent: "")
            // Finder's "Copy as Pathname" shortcut.
            let copyPath = menu.addItem(withTitle: String(localized: "Copy Path"), action: #selector(BrowserSplitViewController.copySelectionPath(_:)), keyEquivalent: "c")
            copyPath.keyEquivalentModifierMask = [.command, .option]
            menu.addItem(withTitle: String(localized: "Copy URL"), action: #selector(BrowserSplitViewController.copySelectionURL(_:)), keyEquivalent: "")
            let links = NSMenu(title: String(localized: "Copy Temporary Link"))
            for (title, seconds) in BrowserSplitViewController.linkDurations {
                links.addItem(withTitle: title, action: #selector(BrowserSplitViewController.copyTemporaryLink(_:)), keyEquivalent: "").tag = seconds
            }
            menu.addItem(withTitle: String(localized: "Copy Temporary Link"), action: nil, keyEquivalent: "").submenu = links
            menu.addItem(.separator())
            // The standard Find submenu, with its standard item. It narrows the folder
            // on screen to names containing the text.
            let find = NSMenuItem(title: String(localized: "Find"), action: nil, keyEquivalent: "")
            let findMenu = NSMenu(title: String(localized: "Find"))
            findMenu.addItem(withTitle: String(localized: "Find\u{2026}"), action: #selector(BrowserWindowController.focusSearch(_:)), keyEquivalent: "f")
            find.submenu = findMenu
            menu.addItem(find)
        }
    }

    private static func viewMenuItem() -> NSMenuItem {
        submenu(String(localized: "View")) { menu in
            // Finder convention: ⌘1 / ⌘2 switch view layout.
            menu.addItem(withTitle: String(localized: "as List"), action: #selector(BrowserSplitViewController.showAsList(_:)), keyEquivalent: "1")
            menu.addItem(withTitle: String(localized: "as Columns"), action: #selector(BrowserSplitViewController.showAsColumns(_:)), keyEquivalent: "2")
            menu.addItem(.separator())
            // Finder convention: Sort By, with ⌃⌥⌘1…5 for the fields.
            let sortBy = menu.addItem(withTitle: String(localized: "Sort By"), action: nil, keyEquivalent: "")
            sortBy.submenu = SortMenu.makeMenu(shortcuts: true)
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Refresh"), action: #selector(BrowserSplitViewController.refreshListing(_:)), keyEquivalent: "r")
            // Cmd+I: the Finder "Get Info" convention for a metadata inspector.
            menu.addItem(withTitle: String(localized: "Show Inspector"), action: #selector(BrowserSplitViewController.toggleObjectInspector(_:)), keyEquivalent: "i")
            menu.addItem(.separator())
            // Finder convention: ⌃⌘S toggles the sidebar.
            let toggleSidebar = menu.addItem(withTitle: String(localized: "Hide Sidebar"), action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
            toggleSidebar.keyEquivalentModifierMask = [.command, .control]
            menu.addItem(withTitle: String(localized: "Show Two Panes"), action: #selector(BrowserSplitViewController.toggleSecondPane(_:)), keyEquivalent: "\\")
            // Finder's shortcut.
            let pathBar = menu.addItem(withTitle: String(localized: "Hide Path Bar"), action: #selector(BrowserSplitViewController.togglePathBar(_:)), keyEquivalent: "p")
            pathBar.keyEquivalentModifierMask = [.command, .option]
            let toggleToolbar = menu.addItem(withTitle: String(localized: "Hide Toolbar"), action: #selector(NSWindow.toggleToolbarShown(_:)), keyEquivalent: "t")
            toggleToolbar.keyEquivalentModifierMask = [.command, .option]
            menu.addItem(withTitle: String(localized: "Customize Toolbar…"), action: #selector(NSWindow.runToolbarCustomizationPalette(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Enter Full Screen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
                .keyEquivalentModifierMask = [.command, .control]
        }
    }

    /// Finder's Go menu: history, then hierarchy, then jumping somewhere by name.
    /// Enclosing Folder and Connect live here rather than in View and File because
    /// this is where a Mac user looks for them.
    private static func goMenuItem(favoritesMenuDelegate: any NSMenuDelegate) -> NSMenuItem {
        submenu(String(localized: "Go")) { menu in
            // Saved places are appended by the delegate each time the menu opens.
            menu.delegate = favoritesMenuDelegate
            let back = menu.addItem(withTitle: String(localized: "Back"), action: #selector(BrowserSplitViewController.goBack(_:)), keyEquivalent: "[")
            back.keyEquivalentModifierMask = [.command]
            let forward = menu.addItem(withTitle: String(localized: "Forward"), action: #selector(BrowserSplitViewController.goForward(_:)), keyEquivalent: "]")
            forward.keyEquivalentModifierMask = [.command]
            let enclosing = menu.addItem(
                withTitle: String(localized: "Enclosing Folder"),
                action: #selector(BrowserSplitViewController.navigateToEnclosingFolder(_:)),
                keyEquivalent: String(utf16CodeUnits: [unichar(NSUpArrowFunctionKey)], count: 1)
            )
            enclosing.keyEquivalentModifierMask = [.command]
            let other = menu.addItem(withTitle: String(localized: "Other Pane"), action: #selector(BrowserSplitViewController.switchPane(_:)), keyEquivalent: "\\")
            other.keyEquivalentModifierMask = [.command, .option]
            menu.addItem(.separator())
            let goTo = menu.addItem(withTitle: String(localized: "Go to Folder…"), action: #selector(BrowserSplitViewController.goToFolder(_:)), keyEquivalent: "g")
            goTo.keyEquivalentModifierMask = [.command, .shift]
            menu.addItem(.separator())
            // ⌘K mirrors Finder's "Connect to Server…".
            menu.addItem(withTitle: String(localized: "Connect to Storage Account…"), action: #selector(BrowserSplitViewController.connectStorageAccount(_:)), keyEquivalent: "k")
            menu.addItem(withTitle: String(localized: "Sign In Again\u{2026}"), action: #selector(BrowserSplitViewController.signInAgain(_:)), keyEquivalent: "")
            menu.addItem(withTitle: String(localized: "Update Key\u{2026}"), action: #selector(BrowserSplitViewController.updateKey(_:)), keyEquivalent: "")
        }
    }

    private static func windowMenuItem(target: AppDelegate) -> NSMenuItem {
        submenu(String(localized: "Window")) { menu in
            menu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
            menu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
            menu.addItem(.separator())
            // Xcode's placement and shortcut for getting the launcher back once it has
            // been dismissed — otherwise turning off "show on launch" hides it forever.
            let welcome = menu.addItem(
                withTitle: String(localized: "Welcome to Strata"),
                action: #selector(AppDelegate.showWelcomeWindow(_:)),
                keyEquivalent: "1"
            )
            welcome.keyEquivalentModifierMask = [.command, .shift]
            welcome.target = target
            // Safari's shortcut for its Downloads list.
            let transfers = menu.addItem(
                withTitle: String(localized: "Transfers"),
                action: #selector(AppDelegate.showTransfers(_:)),
                keyEquivalent: "l"
            )
            transfers.keyEquivalentModifierMask = [.command, .option]
            transfers.target = target
            menu.addItem(.separator())
            menu.addItem(withTitle: String(localized: "Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
            NSApp.windowsMenu = menu
        }
    }

    private static func helpMenuItem() -> NSMenuItem {
        submenu(String(localized: "Help")) { menu in
            // There's no Help Book; the README is the manual. Without this the item
            // says "Help isn't available for Strata."
            menu.addItem(withTitle: String(localized: "Strata Help"), action: #selector(AppDelegate.showStrataHelp(_:)), keyEquivalent: "?")
            menu.addItem(withTitle: String(localized: "What\u{2019}s New in Strata"), action: #selector(AppDelegate.showReleaseNotes(_:)), keyEquivalent: "")
            NSApp.helpMenu = menu
        }
    }
}
