import AppKit

/// Classic Mac preferences window: an NSToolbar of icon+label items, one per pane,
/// with the window sizing itself to the selected pane's content. Explicitly NOT the
/// SwiftUI Settings scene. Currently hosts the General pane; add a second pane by
/// appending to `panes`.
@MainActor
final class PreferencesWindowController: NSWindowController {

    // MARK: - Pane registry

    private struct Pane {
        let identifier: String
        let label: String
        let symbolName: String
        let viewController: NSViewController
    }

    private var panes: [String: Pane] = [:]
    /// Toolbar order. The dictionary above has none, and sorting its keys put the
    /// panes in alphabetical order rather than General first.
    private var paneOrder: [String] = []
    private var currentPaneIdentifier: String = ""

    // MARK: - Init

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // No frame autosave: the window sizes to the selected pane's content each
        // time, so a stale saved frame can't clamp it too small.
        window.isRestorable = false
        self.init(window: window)

        for pane in [
            Pane(
                identifier: "general",
                label: String(localized: "General"),
                symbolName: "gearshape",
                viewController: GeneralPreferencesViewController()
            ),
            Pane(
                identifier: "accounts",
                label: String(localized: "Accounts"),
                symbolName: "person.crop.circle",
                viewController: AccountsPreferencesViewController()
            ),
            Pane(
                identifier: "updates",
                label: String(localized: "Updates"),
                symbolName: "arrow.down.circle",
                viewController: UpdatesPreferencesViewController()
            ),
        ] {
            panes[pane.identifier] = pane
            paneOrder.append(pane.identifier)
        }

        let toolbar = NSToolbar(identifier: "StrataPreferencesToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbarStyle = .preference
        window.toolbar = toolbar

        // Restore the last-selected pane, falling back to General if the saved one
        // no longer exists.
        let initialPane = StrataDefaults.preferencesPane.flatMap { panes[$0] != nil ? $0 : nil } ?? "general"
        switchPane(initialPane)
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier(initialPane)
        window.center()
    }

    // MARK: - Pane switching

    func switchPane(_ identifier: String) {
        guard let pane = panes[identifier], let window else { return }
        currentPaneIdentifier = identifier
        StrataDefaults.preferencesPane = identifier
        window.title = pane.label
        guard window.contentViewController !== pane.viewController else { return }
        let before = window.frame
        window.contentViewController = pane.viewController
        let size = pane.viewController.preferredContentSize
        guard size.width > 0, size.height > 0 else { return }
        // Grows or shrinks from the bottom: the toolbar being clicked stays put.
        var after = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        after.origin = NSPoint(x: before.minX, y: before.maxY - after.height)
        let animates = window.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animates { window.setFrame(before, display: false) }
        window.setFrame(after, display: true, animate: animates)
    }
}

// MARK: - NSToolbarDelegate

extension PreferencesWindowController: NSToolbarDelegate {

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        paneOrder.map { NSToolbarItem.Identifier($0) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        paneOrder.map { NSToolbarItem.Identifier($0) }
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        paneOrder.map { NSToolbarItem.Identifier($0) }
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let pane = panes[itemIdentifier.rawValue] else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = pane.label
        item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.label)
        item.target = self
        item.action = #selector(toolbarItemSelected(_:))
        return item
    }

    @objc private func toolbarItemSelected(_ sender: NSToolbarItem) {
        switchPane(sender.itemIdentifier.rawValue)
    }
}

// MARK: - Shared pane chrome

/// Layout and sizing every pane shares: grouped boxes, captions aligned to their
/// control's title, and a window that measures its height from the content instead of
/// guessing it. Subclasses supply `boxes()`.
private class PreferencePaneViewController: NSViewController {

    /// Standard macOS settings-window content width. Height is measured from the
    /// content rather than guessed, so the window hugs each pane.
    static let windowWidth: CGFloat = 520

    /// Where a regular NSButton checkbox's *title* starts, measured from the
    /// button's leading edge. Captions line up with the title, not with the box —
    /// the System Settings / Safari convention.
    static let captionIndent: CGFloat = 20

    /// Wrapping captions can't resolve their own height until something tells them
    /// how wide they are; `viewDidLayout` feeds them their real width.
    private var captions: [NSTextField] = []

    private let stack = NSStackView()

    /// Subclass hook: the pane's grouped boxes, top to bottom.
    func boxes() -> [NSBox] { [] }

    /// Every checkbox with the setting it shows. Other parts of the app change some of
    /// these too — the Welcome window has one — so each is read again on every showing.
    private var checkboxes: [(button: NSButton, get: () -> Bool, set: (Bool) -> Void)] = []

    func checkbox(_ title: String, get: @escaping () -> Bool, set: @escaping (Bool) -> Void) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(checkboxChanged(_:)))
        button.state = get() ? .on : .off
        checkboxes.append((button, get, set))
        return button
    }

    @objc private func checkboxChanged(_ sender: NSButton) {
        checkboxes.first { $0.button === sender }?.set(sender.state == .on)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        for (button, get, _) in checkboxes { button.state = get() ? .on : .off }
    }

    override func loadView() {
        let root = NSView()
        let boxes = boxes()

        stack.setViews(boxes, in: .top)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        // Nothing holds the bottom: the stack is as tall as what's in it, whatever height
        // the window is on its way from, and that's what the window is measured by.
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: Self.windowWidth),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
        ] + boxes.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        view = root

        updatePreferredContentSize()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if syncCaptionWrapWidths() || abs(stack.frame.height + 40 - preferredContentSize.height) > 0.5 {
            updatePreferredContentSize()
        }
    }

    /// Returns true when a width actually changed, so callers can avoid an
    /// unnecessary second layout pass (and the loop that would come with it).
    @discardableResult
    private func syncCaptionWrapWidths() -> Bool {
        var changed = false
        for caption in captions {
            let width = caption.frame.width
            guard width > 0, abs(caption.preferredMaxLayoutWidth - width) > 0.5 else { continue }
            caption.preferredMaxLayoutWidth = width
            changed = true
        }
        return changed
    }

    private func updatePreferredContentSize() {
        view.layoutSubtreeIfNeeded()
        syncCaptionWrapWidths()
        view.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: Self.windowWidth, height: stack.frame.height + 40)
    }

    // MARK: - Building blocks

    /// A control with its explanatory caption beneath it. The caption is indented to
    /// the control's title and pinned to the trailing edge, so it wraps to the real
    /// available width instead of a hardcoded one that left a lopsided right margin.
    func setting(_ control: NSView, caption text: String) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        captions.append(label)

        control.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(control)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            control.topAnchor.constraint(equalTo: container.topAnchor),
            control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),
            // 4pt binds the caption to its control; the 10pt between settings in
            // `makeBox` then reads as the larger gap, which is what makes the
            // grouping legible.
            label.topAnchor.constraint(equalTo: control.bottomAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.captionIndent),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    /// Grouped box, System Settings style, so each setting reads as intentional.
    func makeBox(titled title: String, content: [NSView]) -> NSBox {
        let group = NSStackView(views: content)
        group.orientation = .vertical
        // Each row spans the box, so the wrapping captions inside them get a width to
        // wrap against. `.width` alone lets a row of controls shrink to fit instead.
        group.alignment = .width
        group.spacing = 10
        group.translatesAutoresizingMaskIntoConstraints = false

        let box = NSBox()
        box.title = title
        box.translatesAutoresizingMaskIntoConstraints = false
        let boxContent = box.contentView ?? NSView()
        boxContent.addSubview(group)
        NSLayoutConstraint.activate([
            group.topAnchor.constraint(equalTo: boxContent.topAnchor, constant: 6),
            group.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor, constant: -10),
            group.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor, constant: 8),
            group.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor, constant: -8),
        ] + content.map { $0.widthAnchor.constraint(equalTo: group.widthAnchor) })
        return box
    }
}

// MARK: - General pane

private final class GeneralPreferencesViewController: PreferencePaneViewController {

    /// Pop-up listing the current download folder plus an "Other…" escape, the same
    /// shape as Safari's "File download location".
    private let downloadLocationPopUp = NSPopUpButton(frame: .zero, pullsDown: false)

    override func boxes() -> [NSBox] {
        [makeStartupBox(), makeUploadsBox(), makeDownloadsBox(), makeTransfersBox()]
    }

    // MARK: - Startup

    private func makeStartupBox() -> NSBox {
        let checkbox = checkbox(
            String(localized: "Reopen windows and tabs on launch"),
            get: { StrataDefaults.reconnectOnLaunch }, set: { StrataDefaults.reconnectOnLaunch = $0 }
        )
        let welcomeCheckbox = self.checkbox(
            String(localized: "Show the Welcome window on launch"),
            get: { StrataDefaults.showWelcomeOnLaunch }, set: { StrataDefaults.showWelcomeOnLaunch = $0 }
        )

        return makeBox(titled: String(localized: "Startup"), content: [
            setting(checkbox, caption:
                String(localized: """
                    Each window and tab goes back to the account and folder it was showing. \
                    Signing in is up to the Azure and AWS CLIs; keys you enter stay in your Keychain.
                    """)
            ),
            setting(welcomeCheckbox, caption:
                String(localized: """
                    Only when there are no windows to reopen. Window ▸ Welcome to Strata \
                    opens it any time.
                    """)
            ),
        ])
    }

    // MARK: - Uploads

    private func makeUploadsBox() -> NSBox {
        let checkbox = checkbox(
            String(localized: "Ask before uploading"),
            get: { StrataDefaults.askBeforeUploading }, set: { StrataDefaults.askBeforeUploading = $0 }
        )

        return makeBox(titled: String(localized: "Uploads"), content: [
            setting(checkbox, caption:
                String(localized: """
                    Shows the storage event each file will send before the upload starts. \
                    When off, uploads begin immediately and the events appear in the Transfers list.
                    """)
            ),
        ])
    }

    // MARK: - Downloads

    private func makeDownloadsBox() -> NSBox {
        let locationLabel = NSTextField(labelWithString: String(localized: "Save downloaded files to:"))

        downloadLocationPopUp.target = self
        downloadLocationPopUp.action = #selector(downloadLocationChanged(_:))
        rebuildDownloadLocationMenu()

        let locationRow = NSStackView(views: [locationLabel, downloadLocationPopUp])
        locationRow.orientation = .horizontal
        locationRow.spacing = 8
        locationRow.alignment = .firstBaseline

        let askCheckbox = checkbox(
            String(localized: "Ask for each download"),
            get: { StrataDefaults.askWhereToSaveDownloads }, set: { StrataDefaults.askWhereToSaveDownloads = $0 }
        )

        return makeBox(titled: String(localized: "Downloads"), content: [
            locationRow,
            setting(askCheckbox, caption:
                String(localized: """
                    File ▸ Download saves here without asking. Download To… always asks, \
                    and dragging something to the Finder downloads it wherever you drop it.
                    """)
            ),
        ])
    }

    // MARK: - Transfers

    private func makeTransfersBox() -> NSBox {
        let checkbox = checkbox(
            String(localized: "Notify me when transfers finish"),
            get: { StrataDefaults.notifyWhenTransfersFinish }, set: { StrataDefaults.notifyWhenTransfersFinish = $0 }
        )
        return makeBox(titled: String(localized: "Transfers"), content: [
            setting(checkbox, caption:
                String(localized: """
                    Only while Strata is in the background. A batch of transfers gets one \
                    notification when the last of them is done.
                    """)
            ),
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        rebuildDownloadLocationMenu()
    }

    /// Shows the folder with its real Finder icon, plus the "Other…" chooser.
    private func rebuildDownloadLocationMenu() {
        let directory = StrataDefaults.downloadDirectory
        let menu = NSMenu()

        let current = NSMenuItem(title: directory.lastPathComponent, action: nil, keyEquivalent: "")
        let icon = NSWorkspace.shared.icon(forFile: directory.path)
        icon.size = NSSize(width: 16, height: 16)
        current.image = icon
        current.representedObject = directory
        menu.addItem(current)
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Other\u{2026}"), action: nil, keyEquivalent: "")

        downloadLocationPopUp.menu = menu
        downloadLocationPopUp.selectItem(at: 0)
    }

    // MARK: - Actions

    @objc private func downloadLocationChanged(_ sender: NSPopUpButton) {
        // Index 0 is the current folder; the last item is "Other…".
        guard sender.indexOfSelectedItem != 0 else { return }
        guard let window = view.window else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose where downloaded files are saved")
        panel.directoryURL = StrataDefaults.downloadDirectory
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let url = panel.url {
                StrataDefaults.downloadDirectory = url
            }
            // Rebuild either way, so cancelling restores the previous selection.
            self?.rebuildDownloadLocationMenu()
        }
    }
}

// MARK: - Accounts pane

/// The accounts with keys in the Keychain, and where the Azure and AWS CLIs are. Strata
/// finds those by itself in the usual places, so their fields are only for an install it
/// can't find — and it shows what it found, so "which `az` is Strata using?" has an answer.
private final class AccountsPreferencesViewController: PreferencePaneViewController, NSTableViewDataSource, NSTableViewDelegate {

    private struct Tool {
        let name: String
        let label: String
        let get: () -> String?
        let set: (String?) -> Void
    }

    private let tools = [
        Tool(name: "az", label: String(localized: "Azure CLI:"), get: { StrataDefaults.azureCLIPath }, set: { StrataDefaults.azureCLIPath = $0 }),
        Tool(name: "aws", label: String(localized: "AWS CLI:"), get: { StrataDefaults.awsCLIPath }, set: { StrataDefaults.awsCLIPath = $0 }),
    ]
    private var fields: [NSTextField] = []
    /// Under each field: the program in use, or what's wrong with the path given.
    private var statuses: [NSTextField] = []

    override func boxes() -> [NSBox] {
        var rows: [NSView] = []
        for (index, tool) in tools.enumerated() {
            let label = NSTextField(labelWithString: tool.label)
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 70).isActive = true

            let field = NSTextField(string: tool.get() ?? "")
            field.placeholderString = String(localized: "Find it for me")
            field.lineBreakMode = .byTruncatingMiddle
            field.tag = index
            field.target = self
            field.action = #selector(pathEdited(_:))
            // Save on leaving the field too, not only on Return.
            field.cell?.sendsActionOnEndEditing = true
            field.setAccessibilityLabel(tool.label)
            fields.append(field)

            let choose = NSButton(title: String(localized: "Choose\u{2026}"), target: self, action: #selector(choose(_:)))
            choose.bezelStyle = .rounded
            choose.tag = index

            let row = NSStackView(views: [label, field, choose])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.distribution = .fill
            row.spacing = 8
            field.setContentHuggingPriority(.init(1), for: .horizontal)

            let status = NSTextField(labelWithString: String(localized: "Looking\u{2026}"))
            status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            status.lineBreakMode = .byTruncatingMiddle
            status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            statuses.append(status)
            // Lined up under the field rather than under its label.
            let statusRow = NSStackView(views: [status])
            statusRow.edgeInsets = NSEdgeInsets(top: 0, left: 80, bottom: 0, right: 0)
            let group = NSStackView(views: [row, statusRow])
            group.orientation = .vertical
            group.alignment = .width
            group.spacing = 4
            for part in [row, statusRow] { part.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true }
            rows.append(group)
        }
        let caption = NSTextField(wrappingLabelWithString:
            String(localized: """
                Strata signs in through these tools, the same way they do in Terminal. \
                Leave a field empty to let Strata find the tool itself.
                """)
        )
        caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        caption.textColor = .secondaryLabelColor
        rows.append(caption)
        return [makeSavedBox(), makeBox(titled: String(localized: "Command-Line Tools"), content: rows)]
    }

    // MARK: - Saved keys

    private var saved: [(account: ProviderAccount, detail: String)] = []
    private let savedTable = KeyNavTableView()
    private let forgetButton = NSButton(title: String(localized: "Forget\u{2026}"), target: nil, action: nil)

    private func makeSavedBox() -> NSBox {
        for identifier in ["name", "detail"] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = identifier == "name" ? String(localized: "Account") : String(localized: "Kind")
            column.width = identifier == "name" ? 170 : 250
            savedTable.addTableColumn(column)
        }
        savedTable.style = .fullWidth
        savedTable.rowHeight = 22
        savedTable.dataSource = self
        savedTable.delegate = self
        savedTable.setAccessibilityLabel(String(localized: "Saved Keys"))
        let scroll = NSScrollView()
        scroll.documentView = savedTable
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: 118).isActive = true

        forgetButton.bezelStyle = .rounded
        forgetButton.target = self
        forgetButton.action = #selector(forget(_:))
        let caption = NSTextField(wrappingLabelWithString: String(localized: "Their keys are in your Keychain. Add one with Go \u{25B8} Connect to Storage Account\u{2026}"))
        caption.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        caption.textColor = .secondaryLabelColor
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [caption, NSView(), forgetButton])
        footer.alignment = .firstBaseline
        return makeBox(titled: String(localized: "Saved Keys"), content: [scroll, footer])
    }

    private func reloadSaved() {
        saved = SavedAccountStore().accounts.map { ($0.account, $0.account.kind.displayName + " \u{00B7} " + $0.detail) }
            + S3ServiceStore().services.filter { $0.profile == nil }.map {
                (ProviderAccount(kind: .s3Compatible, name: $0.name), ConnectableAccount(service: $0).detail)
            }
        savedTable.reloadData()
        forgetButton.isEnabled = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { saved.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let isName = tableColumn?.identifier.rawValue == "name"
        let label = NSTextField(labelWithString: isName ? saved[row].account.name : saved[row].detail)
        label.lineBreakMode = .byTruncatingTail
        label.textColor = isName ? .labelColor : .secondaryLabelColor
        label.toolTip = label.stringValue
        let cell = NSTableCellView()
        cell.textField = label
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { forgetButton.isEnabled = savedTable.selectedRow >= 0 }

    @objc private func forget(_ sender: Any?) {
        guard let window = view.window, saved.indices.contains(savedTable.selectedRow) else { return }
        SavedKeys.confirmForgetting(saved[savedTable.selectedRow].account, in: window) { [weak self] in self?.reloadSaved() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        reloadSaved()
        for (index, tool) in tools.enumerated() {
            fields[index].stringValue = tool.get() ?? ""
        }
        tools.indices.forEach(updateStatus)
    }

    /// Says which program will run. A path that doesn't lead to one is passed over in
    /// favour of whatever Strata finds, and nothing used to say so.
    private func updateStatus(_ index: Int) {
        let typed = tools[index].get()
        Task { @MainActor in
            let found = await CLIProcess.locate(tools[index].name, explicitPath: typed)
            guard typed == tools[index].get() else { return }
            let status = CLIPathStatus(typed: typed, found: found)
            statuses[index].stringValue = status.text
            statuses[index].toolTip = status.text
            statuses[index].textColor = status.isProblem ? .systemRed : .secondaryLabelColor
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        // Commit a path still being typed when the window closes or the pane changes.
        view.window?.makeFirstResponder(nil)
    }

    @objc private func pathEdited(_ sender: NSTextField) {
        let path = sender.stringValue.trimmingCharacters(in: .whitespaces)
        tools[sender.tag].set(path.isEmpty ? nil : path)
        updateStatus(sender.tag)
    }

    @objc private func choose(_ sender: NSButton) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose the \u{201C}\(tools[sender.tag].name)\u{201D} program.")
        panel.directoryURL = URL(fileURLWithPath: "/usr/local/bin")
        let index = sender.tag
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.fields[index].stringValue = url.path
            self.tools[index].set(url.path)
            self.updateStatus(index)
        }
    }
}

// MARK: - Updates pane

private final class UpdatesPreferencesViewController: PreferencePaneViewController {

    /// Resolved lazily from the app delegate rather than injected: the Preferences
    /// window is built on demand and the coordinator is created at launch, so there is
    /// no ordering problem to solve — and nothing else needs to own it.
    private var coordinator: UpdateCoordinator? {
        (NSApp.delegate as? AppDelegate)?.updateCoordinator
    }

    private let lastCheckLabel = NSTextField(labelWithString: "")
    private let checkNow = NSButton(title: String(localized: "Check Now"), target: nil, action: nil)
    private var installs: NSButton?
    private var checksObservation: NSKeyValueObservation?

    override func boxes() -> [NSBox] {
        [makeUpdatesBox()]
    }

    private func makeUpdatesBox() -> NSBox {
        let checks = checkbox(
            String(localized: "Check for updates automatically"),
            get: { [weak self] in self?.coordinator?.updater?.automaticallyChecksForUpdates == true },
            set: { [weak self] in
                self?.coordinator?.updater?.automaticallyChecksForUpdates = $0
                self?.refresh()
            }
        )
        let installs = checkbox(
            String(localized: "Install updates automatically"),
            get: { [weak self] in self?.coordinator?.updater?.automaticallyDownloadsUpdates == true },
            set: { [weak self] in self?.coordinator?.updater?.automaticallyDownloadsUpdates = $0 }
        )
        checks.isEnabled = coordinator?.updater != nil
        self.installs = installs

        let version = UpdateCoordinator.currentVersionString() ?? String(localized: "unknown")
        let versionLabel = NSTextField(labelWithString: String(localized: "You have Strata \(version)."))
        versionLabel.isSelectable = true
        for label in [versionLabel, lastCheckLabel] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
        }
        let labels = NSStackView(views: [versionLabel, lastCheckLabel])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2

        checkNow.target = self
        checkNow.action = #selector(checkNow(_:))
        checkNow.bezelStyle = .rounded

        let footer = NSStackView(views: [labels, NSView(), checkNow])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        return makeBox(titled: String(localized: "Updates"), content: [
            setting(checks, caption: UpdateCoordinator.isDevelopmentBuild
                ? String(localized: "This is a development build, which doesn\u{2019}t update itself.")
                : String(localized: "Once a day. Nothing about you or your storage accounts is sent.")
            ),
            setting(installs, caption:
                String(localized: """
                    Updates download in the background and are installed when you quit, or \
                    straight away from the button in the title bar.
                    """)
            ),
            footer,
        ])
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refresh()
        checksObservation = coordinator?.updater?.observe(\.canCheckForUpdates) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        checksObservation = nil
    }

    private func refresh() {
        let updater = coordinator?.updater
        // Sparkle allows this only while it's allowed to look for them.
        installs?.isEnabled = updater?.allowsAutomaticUpdates == true
        installs?.state = updater?.automaticallyDownloadsUpdates == true ? .on : .off
        checkNow.isEnabled = coordinator?.canCheck == true
        lastCheckLabel.stringValue = updater?.lastUpdateCheckDate.map {
            String(localized: "Last checked \($0.formatted(.relative(presentation: .named))).")
        } ?? String(localized: "Not checked yet.")
    }

    @objc private func checkNow(_ sender: Any?) {
        coordinator?.check()
    }
}
