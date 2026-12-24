import AppKit
import QuickLookUI

/// Hosts the container sidebar, object list, and inspector, and coordinates between
/// them. Owns the connected provider and the Connect / Refresh / Upload / Inspector
/// actions (reached from the menu bar and toolbar via the responder chain).
@MainActor
final class BrowserSplitViewController: NSSplitViewController, NSToolbarItemValidation {

    let sidebar = ContainerSidebarViewController()
    let inspector = InspectorViewController()

    /// List/Columns switcher; the window controller hosts it in the toolbar.
    let browseModeControl = BrowserSplitViewController.makeBrowseModeControl()

    static func makeBrowseModeControl() -> NSSegmentedControl {
        NSSegmentedControl(
            images: [
                NSImage(systemSymbolName: "list.bullet", accessibilityDescription: String(localized: "List")) ?? NSImage(),
                NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: String(localized: "Columns")) ?? NSImage(),
            ],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
    }

    /// Whether this window restores the last browsed folder on launch. Only the first
    /// window does; ⌘N should open a fresh view of the account, not a second copy of
    /// wherever you were.
    var restoresLastLocation = false

    /// Left to right. There's always one.
    private(set) var panes = [BrowserPane()]
    /// The pane last clicked in. The sidebar, the inspector, the toolbar and every command
    /// are about this one.
    private(set) lazy var activePane = panes[0]
    var content: BrowserContentViewController { activePane.content }
    var provider: (any StorageProvider)? { activePane.provider }
    private var account: ProviderAccount? { activePane.account }
    private let panesController = PanesViewController()
    private var focusObservation: NSKeyValueObservation?
    /// The Find text to show in the toolbar: it empties when a folder is left, and each
    /// pane has its own.
    var onFilterChange: ((String) -> Void)?

    /// The last thing `explain` had to say, for tests, which can't dismiss an alert.
    var lastExplanation: String?
    /// Answers questions in place of an alert, for the same reason.
    var answersQuestions: ((NSAlert) -> Bool)?
    private let quickLook = QuickLookController()
    private var hasAttemptedReconnect = false
    /// Replaceable in tests.
    var makeProvider: (ProviderAccount) -> any StorageProvider = ProviderFactory.make(for:)
    /// A tab from the saved session, to reopen when this window first appears
    /// instead of the single "last account" reconnect.
    private var pendingSessionTab: BrowserSession.Tab?

    /// What this tab would need to reopen as it is: nil until it's connected. A
    /// restored tab that hasn't been brought to the front yet (so hasn't connected)
    /// still reports the tab it's waiting to reopen, or it would drop out of the next
    /// save.
    var sessionTab: BrowserSession.Tab? {
        if let pendingSessionTab { return pendingSessionTab }
        let saved = panes.compactMap { $0.saved() }
        guard let first = saved.first else { return nil }
        return BrowserSession.Tab(account: first.account, container: first.container, prefix: first.prefix, mode: first.mode, second: saved.dropFirst().first)
    }

    /// Reopens a saved tab once the window appears.
    func restore(_ tab: BrowserSession.Tab) {
        pendingSessionTab = tab
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 400
        sidebarItem.canCollapse = true
        addSplitViewItem(sidebarItem)

        let contentItem = NSSplitViewItem(viewController: panesController)
        contentItem.minimumThickness = Self.onePaneWidth
        addSplitViewItem(contentItem)

        let inspectorItem = NSSplitViewItem(inspectorWithViewController: inspector)
        inspectorItem.minimumThickness = 260
        inspectorItem.maximumThickness = 380
        inspectorItem.canCollapse = true
        // Keep the window fixed and resize the center pane when the inspector
        // toggles (Xcode-style), rather than growing/shrinking the whole window.
        inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        // Hidden by default; the last shown/hidden choice is restored across launches.
        inspectorItem.isCollapsed = !StrataDefaults.inspectorVisible
        addSplitViewItem(inspectorItem)

        // Persist the sidebar and inspector widths across launches. Shared by every
        // browser window, which is what Finder does too.
        if StrataDefaults.autosavesLayout { splitView.autosaveName = "StrataBrowserSplit" }

        sidebar.onSelectContainer = { [weak self] container in
            guard let self else { return }
            self.open(container, in: self.activePane)
        }

        quickLook.sourceFrameProvider = { [weak self] in self?.content.selectedRowScreenRect }
        quickLook.keyForwarder = { [weak self] event in self?.content.forwardKeyDown(event) }

        sidebar.onSelectFavorite = { [weak self] favorite in
            self?.goToFavorite(favorite)
        }
        sidebar.onReselect = { [weak self] location in
            // Already there: nothing to load again.
            guard let self, self.content.location != location else { return }
            self.activePane.containerName = location.container
            self.content.location = location
        }
        sidebar.onDropFiles = { [weak self] urls, location in
            // Dropping files on a saved place or a container uploads them there,
            // wherever the browser happens to be pointed.
            self?.startUpload(sources: urls, to: location)
        }

        sidebar.onDropObjects = { [weak self] objects, location in self?.copyObjects(objects, to: location) }
        wire(activePane)
        panesController.loadViewIfNeeded()
        panesController.show([content])

        browseModeControl.target = self
        browseModeControl.action = #selector(switchBrowseMode(_:))
        inspector.view.setAccessibilityLabel(String(localized: "Inspector"))
        // Restore the last-used browse layout (List/Columns) from the previous launch.
        setBrowseMode(BrowseMode(rawValue: StrataDefaults.browseMode) ?? .list)

        NotificationCenter.default.addObserver(self, selector: #selector(transferQueueChanged), name: .transferQueueDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(signedIn(_:)), name: .didSignIn, object: nil)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        followFocus()
        // Deferred to here rather than viewDidLoad because connecting updates the
        // window title, and there is no window yet at load time.
        guard !hasAttemptedReconnect else { return }
        hasAttemptedReconnect = true
        if let tab = pendingSessionTab {
            pendingSessionTab = nil
            reopen(tab)
        } else {
            reconnectToLastAccount()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Reconnect

    /// Reopens the last account on launch. Credentials are the `az` CLI's problem, so
    /// this is just a name and a fresh token request — if the CLI session has expired
    /// the browse surface reports it the same way it would after any other failure.
    private func reconnectToLastAccount() {
        guard StrataDefaults.reconnectOnLaunch, let account = StrataDefaults.lastAccount else { return }
        connect(account: account, restoring: restoresLastLocation ? StrataDefaults.lastLocation : nil)
    }

    // MARK: - Actions

    @objc func connectStorageAccount(_ sender: Any?) {
        let picker = ConnectAccountViewController(
            loader: { kind in
                switch kind {
                case .azureBlob:
                    return ConnectableAccountList(azure: try await AzureSignIns.storageAccounts())
                case .s3:
                    // Profiles come off disk, so this is effectively instant — but it
                    // stays async because the Azure side isn't and the picker shouldn't
                    // care which it's asking.
                    return ConnectableAccountList(AWSConfigFile.profilesOnDisk().map(ConnectableAccount.init(awsProfile:)))
                case .s3Compatible:
                    return ConnectableAccountList(S3ServiceStore().services.map(ConnectableAccount.init(service:)))
                }
            },
            // Opens on whichever provider this window is already connected to, so
            // reconnecting elsewhere in the same cloud doesn't start with a switch.
            initialKind: account?.kind ?? .azureBlob,
            onConnect: { [weak self] account in self?.connect(account: account) },
            onCancel: {}
        )
        presentAsSheet(picker)
    }

    /// Signs in to the active pane's account: because it needs it, or to be somebody else.
    @objc func signInAgain(_ sender: Any?) {
        guard let account, let signIn = signIn(for: activePane) else { return }
        let pane = activePane, connection = pane.connectToken
        presentAsSheet(SignInViewController(signIn, onSignedIn: { [weak self] in
            // Already on its way if it was waiting for this.
            guard let self, pane.account == account, pane.connectToken == connection else { return }
            self.reconnect(pane)
        }))
    }

    private func signIn(for pane: BrowserPane) -> SignIn? {
        pane.neededSignIn ?? pane.account.flatMap { SignIn.usual(for: $0.kind, name: $0.name) }
    }

    /// Whoever was waiting for a sign-in can go ahead, in this window or any other.
    @objc private func signedIn(_ notification: Notification) {
        guard let kind = notification.object as? ProviderKind else { return }
        for pane in panes where pane.neededSignIn?.kind == kind { reconnect(pane) }
    }

    private func reconnect(_ pane: BrowserPane) {
        guard let account = pane.account else { return }
        connect(account: account, restoring: pane.content.location ?? pane.pendingRestoreLocation, in: pane)
    }

    @objc func refreshListing(_ sender: Any?) {
        // With no containers to show, the connection is what needs trying again.
        if let account, sidebar.containers.isEmpty {
            connect(account: account, restoring: activePane.pendingRestoreLocation)
        } else {
            content.reload()
        }
    }

    @objc func switchBrowseMode(_ sender: NSSegmentedControl) {
        setBrowseMode(BrowseMode(rawValue: sender.selectedSegment) ?? .list)
    }

    @objc func showAsList(_ sender: Any?) { setBrowseMode(.list) }
    @objc func showAsColumns(_ sender: Any?) { setBrowseMode(.columns) }

    private func setBrowseMode(_ mode: BrowseMode) {
        content.mode = mode
        browseModeControl.selectedSegment = mode.rawValue
        StrataDefaults.browseMode = mode.rawValue
        (NSApp.delegate as? AppDelegate)?.scheduleSessionSave()
    }

    @objc func toggleObjectInspector(_ sender: Any?) {
        guard let item = splitViewItems.last, item.behavior == .inspector else { return }
        item.animator().isCollapsed.toggle()
        StrataDefaults.inspectorVisible = !item.isCollapsed
    }

    @objc func uploadFiles(_ sender: Any?) {
        guard let window = view.window, let provider, let location = content.location else {
            NSSound.beep()
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Upload")
        let destination = location.prefix.isEmpty ? location.container : "\(location.container)/\(location.prefix)"
        panel.message = String(localized: "Choose files or folders to upload to \(destination)")

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            self?.startUpload(sources: panel.urls, to: location, provider: provider)
        }
    }

    // Enable the actions only when they make sense.
    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.action {
        case #selector(uploadFiles(_:)):
            return provider != nil && content.location != nil
        case #selector(refreshListing(_:)):
            return provider != nil
        case #selector(downloadSelection(_:)), #selector(deleteSelection(_:)):
            return validateUserInterfaceItem(item)
        case #selector(navigateHistory(_:)):
            if let group = item as? NSToolbarItemGroup, group.subitems.count == 2 {
                group.subitems[0].isEnabled = activePane.history.canGoBack
                group.subitems[1].isEnabled = activePane.history.canGoForward
            }
            return true
        default:
            return true
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(navigateToEnclosingFolder(_:)):
            // While text is being edited, ⌘↑ means "go to the start".
            return content.canNavigateUp && !isEditingText
        case #selector(openSelection(_:)):
            // One folder to go into, or any number of blobs to download.
            let selection = content.selection
            return provider != nil && !selection.isEmpty && (selection.count == 1 || !selection.contains(where: \.isPrefix))
        case #selector(sortBy(_:)):
            if let menuItem = item as? NSMenuItem, let key = menuItem.representedObject as? SortKey {
                menuItem.state = content.sort.key == key ? .on : .off
            }
            return provider != nil
        case #selector(NSSplitViewController.toggleSidebar(_:)):
            if let menuItem = item as? NSMenuItem {
                let collapsed = splitViewItems.first?.isCollapsed ?? false
                menuItem.title = collapsed ? String(localized: "Show Sidebar") : String(localized: "Hide Sidebar")
            }
            return true
        case #selector(refreshListing(_:)):
            return provider != nil
        case #selector(showAsList(_:)):
            (item as? NSMenuItem)?.state = content.mode == .list ? .on : .off
            return true
        case #selector(showAsColumns(_:)):
            (item as? NSMenuItem)?.state = content.mode == .columns ? .on : .off
            return true
        case #selector(uploadFiles(_:)), #selector(newFolder(_:)):
            return provider != nil && content.location != nil
        case #selector(renameSelection(_:)):
            return provider != nil && content.selection.count == 1 && !isEditingText
        case #selector(copyTemporaryLink(_:)):
            return provider != nil && !content.downloadableSelection.isEmpty
        case #selector(copySelectionName(_:)), #selector(copySelectionPath(_:)):
            return !content.selection.isEmpty
        case #selector(copySelectionURL(_:)):
            // Folders have no address of their own.
            return !content.downloadableSelection.isEmpty
        case #selector(toggleSecondPane(_:)):
            (item as? NSMenuItem)?.title = panes.count > 1 ? String(localized: "Show One Pane") : String(localized: "Show Two Panes")
            return true
        case #selector(switchPane(_:)):
            return otherPane != nil
        case #selector(copyToOtherPane(_:)):
            return provider != nil && !content.selection.isEmpty && otherPane?.provider != nil && otherPane?.content.location != nil
        case #selector(togglePathBar(_:)):
            (item as? NSMenuItem)?.title = content.showsPathBar ? String(localized: "Hide Path Bar") : String(localized: "Show Path Bar")
            return true
        case #selector(downloadSelection(_:)), #selector(downloadSelectionTo(_:)):
            return provider != nil && !content.selection.isEmpty
        case #selector(deleteSelection(_:)):
            // ⌘⌫ also means "delete to the start of the line". While text is being edited
            // (the Find field, a favorite's name) it belongs to the text.
            return provider != nil && !content.selection.isEmpty && !isEditingText
        case #selector(toggleQuickLook(_:)):
            if let menuItem = item as? NSMenuItem {
                menuItem.title = quickLook.isPreviewing ? String(localized: "Close Quick Look") : String(localized: "Quick Look")
            }
            // Closing only needs the panel to be open; opening needs a blob selected.
            return quickLook.isPreviewing || (provider != nil && !content.downloadableSelection.isEmpty)
        case #selector(toggleObjectInspector(_:)):
            if let menuItem = item as? NSMenuItem {
                let collapsed = (splitViewItems.last?.isCollapsed ?? true)
                menuItem.title = collapsed ? String(localized: "Show Inspector") : String(localized: "Hide Inspector")
            }
            return true
        case #selector(connectStorageAccount(_:)):
            return true
        case #selector(signInAgain(_:)):
            return signIn(for: activePane) != nil
        case #selector(goBack(_:)):
            return activePane.history.canGoBack
        case #selector(goForward(_:)):
            return activePane.history.canGoForward
        case #selector(goToFolder(_:)):
            return provider != nil
        case #selector(paste(_:)):
            guard provider != nil, content.location != nil else { return false }
            return ObjectDrag.isOn(.general) || !Self.fileURLsOnPasteboard().isEmpty
        case #selector(addToSidebar(_:)):
            guard let account, let location = favoritableLocation() else { return false }
            // Disabled rather than silently making a second copy of the same place.
            return !FavoritesStore.shared.contains(account: account, location: location)
        default:
            return true
        }
    }

    private var isEditingText: Bool {
        (view.window?.firstResponder as? NSText)?.isEditable ?? false
    }

    // MARK: - Upload

    /// Files dropped on the Dock icon, until there's a folder open to put them in.
    private var dockFiles: [URL] = []

    /// A drop on the Dock icon doesn't say where, so the destination is confirmed first.
    /// Strata may only just have been launched by it, in which case it waits for the
    /// window to reconnect.
    func uploadFromDock(_ urls: [URL]) {
        dockFiles += urls
        uploadWaitingDockFiles()
    }

    private func uploadWaitingDockFiles() {
        guard !dockFiles.isEmpty, let provider, let location = content.location, let window = view.window else { return }
        let urls = dockFiles
        dockFiles = []
        let alert = NSAlert()
        alert.messageText = urls.count == 1
            ? String(localized: "Upload \u{201C}\(urls[0].lastPathComponent)\u{201D} to \u{201C}\(location.segments.last ?? location.container)\u{201D}?")
            : String(localized: "Upload \(urls.count) items to \u{201C}\(location.segments.last ?? location.container)\u{201D}?")
        alert.informativeText = String(localized: "They\u{2019}ll go to \(location.path) in \(provider.account.name).")
        if urls.count == 1 { alert.informativeText = String(localized: "It\u{2019}ll go to \(location.path) in \(provider.account.name).") }
        alert.addButton(withTitle: String(localized: "Upload"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.startUpload(sources: urls, to: location, provider: provider)
        }
    }

    /// Everything here sticks to the account and folder the upload was started for:
    /// checking the destination and asking questions takes time, and the window may be
    /// showing another account by the end of it.
    private func startUpload(sources urls: [URL], to location: BrowserLocation) {
        guard let provider else { NSSound.beep(); return }
        startUpload(sources: urls, to: location, provider: provider)
    }

    func startUpload(sources urls: [URL], to location: BrowserLocation, provider: any StorageProvider) {
        Task { @MainActor in
            let prefix = location.prefix
            let target = UploadTarget.default(for: provider.kind)
            let (planned, skipped) = await Task.detached(priority: .userInitiated) {
                UploadPlanning.survey(urls: urls, prefix: prefix, target: target)
            }.value
            if !skipped.isEmpty, await !self.askAboutSkipped(skipped, uploading: planned.count) { return }
            guard !planned.isEmpty else { return }

            let container = StorageContainer(name: location.container)
            let queued = TransferQueue.shared.claimedUploadKeys(in: container, account: provider.account)
            let existing = await UploadCollisions.existing(among: planned, in: container, provider: provider, queued: queued)
            var resolution = UploadCollisions.Resolution.skip
            if !existing.isEmpty {
                guard let answer = await self.askAboutCollisions(existing, among: planned.map(\.key), in: location, copying: false) else { return }
                resolution = answer
            }
            let resolved = await UploadCollisions.resolve(planned, existing: existing, by: resolution) { key in
                if queued.contains(key) { return true }
                return (try? await provider.objectExists(key, in: container)) ?? false
            }
            guard !resolved.isEmpty else { return }
            if StrataDefaults.askBeforeUploading {
                self.confirmUpload(resolved, to: location, provider: provider)
            } else {
                self.performUploads(resolved, location: location, provider: provider)
            }
        }
    }

    /// Says what a folder upload would leave behind, before it's left behind. True to go
    /// ahead without it.
    private func askAboutSkipped(_ skipped: SkippedFiles, uploading count: Int) async -> Bool {
        guard let window = view.window else { return count > 0 }
        let alert = NSAlert()
        alert.messageText = count == 0
            ? String(localized: "There\u{2019}s nothing here to upload.")
            : skipped.count == 1 ? String(localized: "One item won\u{2019}t be uploaded.") : String(localized: "\(skipped.count) items won\u{2019}t be uploaded.")
        alert.informativeText = skipped.explanation
        if count > 0 { alert.addButton(withTitle: String(localized: "Upload the Rest")) }
        alert.addButton(withTitle: count > 0 ? String(localized: "Cancel") : String(localized: "OK"))
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn && count > 0
    }

    /// The Finder's question, asked once for the whole batch. Nil means don't upload.
    /// Keep Both is the default because it's the answer that destroys nothing.
    func askAboutCollisions(
        _ existing: Set<String>,
        among planned: [String],
        in location: BrowserLocation,
        copying: Bool
    ) async -> UploadCollisions.Resolution? {
        guard let window = view.window else { return nil }
        let folder = location.segments.last ?? location.container
        let alert = NSAlert()
        alert.alertStyle = .warning
        if existing.count == 1, let key = existing.first {
            alert.messageText = String(localized: "\u{201C}\(lastComponent(key))\u{201D} already exists in \u{201C}\(folder)\u{201D}.")
            alert.informativeText = copying
                ? String(localized: "Do you want to replace it with the one you\u{2019}re copying?")
                : String(localized: "Do you want to replace it with the one you\u{2019}re uploading?")
        } else {
            alert.messageText = String(localized: "\(existing.count) of these \(planned.count) items already exist in \u{201C}\(folder)\u{201D}.")
            let names = existing.sorted().prefix(5).map { "\u{2022} " + String($0.dropFirst(location.prefix.count)) }
            let more = existing.count > names.count ? "\n" + String(localized: "\u{2026}and \(existing.count - names.count) more") : ""
            let question = copying
                ? String(localized: "Do you want to replace them with the ones you\u{2019}re copying?")
                : String(localized: "Do you want to replace them with the ones you\u{2019}re uploading?")
            alert.informativeText = question + "\n\n" + names.joined(separator: "\n") + more
        }
        var answers: [UploadCollisions.Resolution?] = [.keepBoth, .replace]
        alert.addButton(withTitle: String(localized: "Keep Both"))
        alert.addButton(withTitle: String(localized: "Replace")).hasDestructiveAction = true
        if planned.count > existing.count {
            alert.addButton(withTitle: String(localized: "Skip"))
            answers.append(.skip)
        }
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        answers.append(nil)
        let response = await alert.beginSheetModal(for: window)
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return answers.indices.contains(index) ? answers[index] : nil
    }

    private func confirmUpload(_ planned: [PlannedUpload], to location: BrowserLocation, provider: any StorageProvider) {
        guard let window = view.window else { return }

        // The differentiator, surfaced at the moment of action: show exactly which
        // event each upload will emit before the user commits.
        let alert = NSAlert()
        alert.messageText = planned.count == 1 ? String(localized: "Upload “\(lastComponent(planned[0].key))”?") : String(localized: "Upload \(planned.count) files?")
        let destination = location.prefix.isEmpty ? String(localized: "\(location.container) (root)") : "\(location.container)/\(location.prefix)"
        var lines = planned.prefix(8).map { String(localized: "• \(lastComponent($0.key)) — \($0.plan.predictedEventSummary)") }
        if planned.count > 8 { lines.append(String(localized: "…and \(planned.count - 8) more")) }
        alert.informativeText = String(localized: "Destination: \(destination)") + "\n\n" + lines.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "Upload"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.performUploads(planned, location: location, provider: provider)
        }
    }

    private func performUploads(_ planned: [PlannedUpload], location: BrowserLocation, provider: any StorageProvider) {
        let container = StorageContainer(name: location.container)
        let destination = location.prefix.isEmpty ? location.container : "\(location.container)/\(location.prefix)"

        // Hand each file to the transfer queue; progress and errors surface there
        // rather than blocking the browser.
        TransferQueue.shared.batchUpdates {
            for item in planned {
                TransferQueue.shared.enqueueUpload(
                    fileURL: item.url,
                    key: item.key,
                    container: container,
                    destination: destination,
                    contentType: item.contentType,
                    plan: item.plan,
                    provider: provider
                )
            }
        }
    }

    // MARK: - Paste

    /// ⌘V uploads files copied in the Finder, and copies objects copied in Strata, here.
    /// Both go exactly the way a drop would.
    @objc func paste(_ sender: Any?) {
        guard let location = content.location, provider != nil else { NSSound.beep(); return }
        let objects = ObjectDrag.read(from: .general)
        if !objects.isEmpty { return copyObjects(objects, to: location) }
        let urls = Self.fileURLsOnPasteboard()
        guard !urls.isEmpty else { NSSound.beep(); return }
        startUpload(sources: urls, to: location)
    }

    private static func fileURLsOnPasteboard() -> [URL] {
        NSPasteboard.general.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
    }

    // MARK: - Download

    /// Download the selection straight to the download folder — Safari's
    /// "Download Linked File". Honours the "Ask for each download" preference.
    @objc func downloadSelection(_ sender: Any?) {
        startDownload(askWhereToSave: StrataDefaults.askWhereToSaveDownloads)
    }

    /// Always ask where to put it — Safari's "Download Linked File As…".
    @objc func downloadSelectionTo(_ sender: Any?) {
        startDownload(askWhereToSave: true)
    }

    // MARK: - Delete

    /// ⌘⌫. A folder is a prefix, and the sheet expands it before asking.
    @objc func deleteSelection(_ sender: Any?) {
        let selection = content.selection
        guard let provider, let containerName = content.selectedContainerName, !selection.isEmpty else {
            NSSound.beep()
            return
        }

        let content = content
        let sheet = DeleteConfirmationViewController(
            selection: selection,
            container: StorageContainer(name: containerName),
            provider: provider
        ) { [weak self] outcome in
            guard let self, case let .deleted(failures) = outcome else { return }
            // Refresh whatever the outcome: a partly-failed delete still removed things,
            // and a listing that still shows them is worse than the failure itself.
            content.reload()
            if !failures.isEmpty { self.reportDeletionFailures(failures) }
        }
        presentAsSheet(sheet)
    }

    private func reportDeletionFailures(_ failures: [DeletionFailure]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = failures.count == 1
            ? String(localized: "One object couldn\u{2019}t be deleted.")
            : String(localized: "\(failures.count) objects couldn\u{2019}t be deleted.")
        // Name the keys rather than only counting them: which ones survived is the
        // thing the user has to act on. Capped, because a listing of hundreds in an
        // alert helps nobody.
        let named = failures.prefix(5).map { String(localized: "\($0.key) — \($0.message)") }
        let more = failures.count > named.count ? "\n" + String(localized: "\u{2026}and \(failures.count - named.count) more.") : ""
        alert.informativeText = named.joined(separator: "\n") + more
        alert.addButton(withTitle: String(localized: "OK"))
        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func startDownload(askWhereToSave: Bool) {
        let objects = content.selection
        guard let provider, let containerName = content.selectedContainerName, !objects.isEmpty else {
            NSSound.beep()
            return
        }
        let container = StorageContainer(name: containerName)

        guard askWhereToSave else {
            enqueueDownloads(objects, in: container, provider: provider, into: StrataDefaults.downloadDirectory)
            return
        }
        // One blob gets a save panel so the name can be edited; several get a folder
        // chooser, since a save panel can only name one file.
        if objects.count == 1, !objects[0].isPrefix {
            presentSavePanel(for: objects[0], in: container, provider: provider)
        } else {
            presentFolderPanel(for: objects, in: container, provider: provider)
        }
    }

    private func presentSavePanel(for object: StorageObject, in container: StorageContainer, provider: any StorageProvider) {
        guard let window = view.window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DownloadPlanning.localName(for: object)
        panel.directoryURL = StrataDefaults.downloadDirectory
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = String(localized: "Download from \(container.name)")
        // NSSavePanel handles the overwrite confirmation itself.
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            TransferQueue.shared.enqueueDownload(object: object, container: container, to: url, provider: provider, replacingExisting: true)
        }
    }

    private func presentFolderPanel(for objects: [StorageObject], in container: StorageContainer, provider: any StorageProvider) {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Download")
        panel.message = objects.count == 1
            ? String(localized: "Choose where to download \u{201C}\(CopyPlanning.name(of: objects[0].key))\u{201D}")
            : String(localized: "Choose where to download \(objects.count) items")
        panel.directoryURL = StrataDefaults.downloadDirectory
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let directory = panel.url else { return }
            self?.enqueueDownloads(objects, in: container, provider: provider, into: directory)
        }
    }

    /// Queues one download per blob, resolving name collisions Finder-style. Names
    /// claimed by any unfinished download — earlier in this batch or from another one
    /// still in the queue — count as taken, since those files aren't on disk to be
    /// found by `fileExists` yet.
    private func enqueueDownloads(
        _ objects: [StorageObject],
        in container: StorageContainer,
        provider: any StorageProvider,
        into directory: URL
    ) {
        let manager = FileManager.default
        var reserved = TransferQueue.shared.claimedDownloadPaths
        for object in objects {
            let url = DownloadPlanning.uniqueURL(
                fileName: DownloadPlanning.localName(for: object),
                in: directory,
                exists: { reserved.contains($0.standardizedFileURL.path) || manager.fileExists(atPath: $0.path) }
            )
            reserved.insert(url.standardizedFileURL.path)
            if object.isPrefix {
                downloadFolder(object, in: container, provider: provider, to: url)
                continue
            }
            TransferQueue.shared.enqueueDownload(object: object, container: container, to: url, provider: provider)
        }
    }

    private func downloadFolder(_ folder: StorageObject, in container: StorageContainer, provider: any StorageProvider, to url: URL) {
        let content = content, name = CopyPlanning.name(of: folder.key)
        let manager = FileManager.default
        // Made before the listing, so nothing else takes the name while that's on its way.
        try? manager.createDirectory(at: url, withIntermediateDirectories: false)
        content.showNotice(String(localized: "Reading \u{201C}\(name)\u{201D}\u{2026}"))
        Task { @MainActor in
            defer { content.showNotice(nil) }
            do {
                try await FolderDownload.start(folder, in: container, provider: provider, to: url)
            } catch {
                if (try? manager.contentsOfDirectory(atPath: url.path))?.isEmpty == true { try? manager.removeItem(at: url) }
                await self.explain(String(localized: "\u{201C}\(name)\u{201D} couldn\u{2019}t be downloaded."), StorageErrorText.message(for: error, kind: provider.kind).full)
            }
        }
    }

    // MARK: - Quick Look

    /// Space (or ⌘Y): preview the selection, or dismiss the panel if it is already
    /// up — the Finder's toggle.
    @objc func toggleQuickLook(_ sender: Any?) {
        if quickLook.isPreviewing {
            quickLook.close()
            return
        }
        guard let object = content.downloadableSelection.first,
              let provider,
              let containerName = content.selectedContainerName else {
            NSSound.beep()
            return
        }
        quickLook.preview(
            object: object,
            container: StorageContainer(name: containerName),
            provider: provider,
            account: provider.account.id,
            openingPanel: true
        )
    }

    /// Swap the open panel's content as the selection moves. Does nothing when the
    /// panel is closed, so ordinary browsing never triggers a fetch.
    private func refreshQuickLookForSelection() {
        guard quickLook.isPreviewing else { return }
        guard let object = content.downloadableSelection.first,
              let provider,
              let containerName = content.selectedContainerName else {
            quickLook.clear()
            return
        }
        quickLook.preview(
            object: object,
            container: StorageContainer(name: containerName),
            provider: provider,
            account: provider.account.id,
            openingPanel: false
        )
    }

    // MARK: - Window title

    /// Titles the window with the folder in view and subtitles it with the account
    /// and full path — so several open windows are told apart in the Window menu.
    func updateWindowTitle(for location: BrowserLocation?) {
        guard let window = view.window else { return }
        guard let location else {
            window.title = account?.name ?? "Strata"
            // The provider stands in for a path before one exists — and now that there
            // can be more than one, it has to come from the connection rather than
            // being hardcoded to Azure.
            window.subtitle = account?.kind.displayName ?? ""
            return
        }
        window.title = location.segments.last ?? location.container
        let path = ([location.container] + location.segments).joined(separator: "/")
        window.subtitle = account.map { String(localized: "\($0.name) — \(path)") } ?? path
    }

    // MARK: - Copying names and addresses

    @objc func copySelectionName(_ sender: Any?) { content.copyNames() }
    @objc func copySelectionPath(_ sender: Any?) { content.copyPaths() }
    @objc func copySelectionURL(_ sender: Any?) { content.copyURLs() }

    @objc func togglePathBar(_ sender: Any?) {
        let shows = !content.showsPathBar
        panes.forEach { $0.content.showsPathBar = shows }
        StrataDefaults.hidesPathBar = !shows
    }

    // MARK: - Go

    /// The toolbar's Back and Forward pair.
    @objc func navigateHistory(_ sender: Any?) {
        guard let group = sender as? NSToolbarItemGroup else { return }
        if group.selectedIndex == 0 { goBack(sender) } else { goForward(sender) }
    }

    /// ⌘[ — Safari/Finder Back.
    @objc func goBack(_ sender: Any?) {
        guard let location = activePane.history.goBack() else { NSSound.beep(); return }
        navigate(toHistory: location)
    }

    /// ⌘] — Forward.
    @objc func goForward(_ sender: Any?) {
        guard let location = activePane.history.goForward() else { NSSound.beep(); return }
        navigate(toHistory: location)
    }

    private func navigate(toHistory location: BrowserLocation) {
        let pane = activePane
        pane.isNavigatingHistory = true
        defer { pane.isNavigatingHistory = false }
        // Moving between containers has to move the sidebar selection too, or the
        // sidebar would claim you are somewhere you are not.
        if location.container != pane.containerName {
            navigate(toTyped: location)
        } else {
            content.location = location
        }
    }

    /// ⇧⌘G — type a path to jump straight there.
    @objc func goToFolder(_ sender: Any?) {
        guard provider != nil else { NSSound.beep(); return }
        let sheet = GoToFolderViewController(
            initialPath: content.location?.path ?? "",
            onGo: { [weak self] location in self?.navigate(toTyped: location) }
        )
        presentAsSheet(sheet)
    }

    private func navigate(toTyped location: BrowserLocation) {
        let pane = activePane
        pane.containerName = location.container
        // Route through the pending-restore hook so selecting the container lands on
        // the requested folder directly, instead of loading its root and then the
        // folder — two listings for one jump.
        pane.pendingRestoreLocation = location
        sidebar.select(StorageContainer(name: location.container))
        if pane.pendingRestoreLocation != nil {
            // The container isn't in the sidebar (not loaded, or gone); go anyway.
            pane.pendingRestoreLocation = nil
            content.location = location
        }
    }

    // MARK: - Favorites

    /// ⌃⌘T — save the selected folder, or the folder in view when nothing is selected.
    /// Finder's command, shortcut, and fallback behaviour.
    @objc func addToSidebar(_ sender: Any?) {
        guard let account, let location = favoritableLocation() else {
            NSSound.beep()
            return
        }
        if !FavoritesStore.shared.perform(
            .add(Favorite(account: account, location: location), at: nil), undo: view.window?.undoManager
        ) {
            NSSound.beep()   // already saved
        }
    }

    /// The place ⌃⌘T would save: a selected folder wins over the folder in view.
    private func favoritableLocation() -> BrowserLocation? {
        if let folder = content.selectedFolder, let container = content.selectedContainerName {
            return BrowserLocation(container: container, prefix: folder.key)
        }
        return content.location
    }

    /// Go-menu entry point: the item carries the favorite's id, since the list can
    /// change between the menu being built and the item being chosen.
    @objc func goToFavoriteMenuItem(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID,
              let favorite = FavoritesStore.shared.favorite(withID: id) else {
            NSSound.beep()
            return
        }
        goToFavorite(favorite)
    }

    /// Jump to a saved place, reconnecting first when it belongs to another account.
    func goToFavorite(_ favorite: Favorite) {
        // Compares the whole account, provider included — two clouds can each have an
        // account called "prod", and jumping to the wrong one would be worse than
        // reconnecting unnecessarily.
        guard favorite.account == account, provider != nil else {
            connect(account: favorite.account, restoring: favorite.location)
            return
        }
        // Deliberately not calling `sidebar.select`: the favorite row stays selected,
        // the way Finder leaves a sidebar favorite highlighted rather than bouncing
        // the selection down to the volume it lives on.
        activePane.containerName = favorite.container
        content.location = favorite.location
    }

    @objc func navigateToEnclosingFolder(_ sender: Any?) {
        content.navigateUp()
    }

    @objc func openSelection(_ sender: Any?) {
        content.openSelection()
    }

    @objc func sortBy(_ sender: Any?) {
        guard let key = (sender as? NSMenuItem)?.representedObject as? SortKey else { return }
        content.setSort(key)
    }

    @objc private func transferQueueChanged() { panes.forEach(noteFinishedTransfers) }

    /// Notes uploads and copies that finish into this pane's account, so its listing can
    /// catch up. Downloads change nothing that's on screen.
    private func noteFinishedTransfers(in pane: BrowserPane) {
        let container = pane.content.location?.container
        for transfer in TransferQueue.shared.transfers where transfer.direction.writes {
            let isRename = transfer.copier?.removesOriginal == true
            // A rename that failed has still left the row showing the name that was typed.
            guard transfer.state == .completed || (isRename && !transfer.isActive) else {
                pane.seenCompletions.remove(transfer.id)
                continue
            }
            guard pane.seenCompletions.insert(transfer.id).inserted, transfer.provider.account == pane.account else { continue }
            if transfer.container.name == container { pane.changedKeys.append(transfer.key) }
            if let copier = transfer.copier, isRename, copier.sourceContainer.name == container { pane.changedKeys.append(copier.sourceKey) }
        }
        if !pane.changedKeys.isEmpty { scheduleRefresh(of: pane) }
    }

    /// One refresh for a batch: when its last upload lands, or every few seconds while a
    /// long one runs. Listing the folder again after each of a thousand files costs a
    /// request (and a redraw) apiece.
    private func scheduleRefresh(of pane: BrowserPane) {
        guard pane.refreshTask == nil else { return }
        pane.refreshTask = Task { @MainActor [weak pane] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(250))
                guard let pane, !Task.isCancelled else { return }
                let stillUploading = TransferQueue.shared.transfers.contains {
                    $0.isActive && $0.direction.writes && $0.provider.account == pane.account
                }
                if !stillUploading { break }
            }
            guard let pane else { return }
            let keys = pane.changedKeys
            pane.changedKeys = []
            pane.refreshTask = nil
            let revealed = pane.keyToReveal
            pane.keyToReveal = nil
            pane.content.reload(showing: keys, revealing: revealed)
        }
    }

    /// The window is closing: stop listing, connecting and previewing for it. Transfers
    /// belong to the queue and carry on.
    func cancelPendingWork() {
        panes.forEach { $0.cancelPendingWork() }
        if quickLook.isPreviewing { quickLook.close() }
    }

    private func lastComponent(_ key: String) -> String {
        var trimmed = key
        if trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    // MARK: - Connect

    /// Shows a container in a pane: at its top, or at the folder being restored.
    private func open(_ container: StorageContainer, in pane: BrowserPane) {
        guard let provider = pane.provider else { return }
        pane.containerName = container.name
        pane.content.provider = provider
        // Restoring the last folder happens here rather than after the container
        // loads, so the listing is fetched once instead of twice.
        if let restore = pane.pendingRestoreLocation, restore.container == container.name {
            pane.pendingRestoreLocation = nil
            pane.content.location = restore
        } else {
            pane.content.location = BrowserLocation(container: container.name, prefix: "")
        }
    }

    /// Connects a pane (the active one, unless told otherwise) to `account`, landing on
    /// `location` once its containers are in. Any earlier connection still being made is
    /// dropped.
    func connect(account: ProviderAccount, restoring location: BrowserLocation? = nil, in chosen: BrowserPane? = nil) {
        let pane = chosen ?? activePane, content = pane.content
        pane.connectToken += 1
        let token = pane.connectToken
        pane.connectTask?.cancel()
        pane.refreshTask?.cancel()
        pane.refreshTask = nil
        pane.changedKeys = []
        pane.keyToReveal = nil
        // Asked to open something before the window first appeared: that wins over the
        // automatic reconnect, which would otherwise replace it moments later.
        hasAttemptedReconnect = true
        pendingSessionTab = nil
        pane.pendingRestoreLocation = location
        pane.neededSignIn = nil
        // The one gate every ingress funnels through — typed, favorited, dragged, or
        // restored. An Azure account name lands in host position of every request
        // URL, so a malformed one must never reach the endpoint (see
        // `AzureStorageEndpoint.isValidAccountName`).
        if account.kind == .azureBlob, !AzureStorageEndpoint.isValidAccountName(account.name) {
            content.showMessage(String(localized: "“\(account.name)” isn’t a valid storage account name.\n\nAccount names are 3–24 lowercase letters and numbers."))
            return
        }
        let provider = makeProvider(account)
        let isActive = pane === activePane
        if isActive, quickLook.isPreviewing { quickLook.close() }
        pane.provider = provider
        pane.account = account
        pane.containers = []
        pane.containerName = nil
        // Locations from a previous account are meaningless in this one.
        pane.history.reset()
        content.reset(for: provider)
        content.showMessage(account.kind == .azureBlob
            ? String(localized: "Loading containers from \(account.name)…")
            : String(localized: "Loading buckets from \(account.name)…"))
        if isActive {
            sidebar.currentAccount = account
            sidebar.setContainers([])
            updateWindowTitle(for: nil)
            StrataDefaults.lastAccount = account
        }

        pane.connectTask = Task { @MainActor [weak self] in
            do {
                let containers = try await provider.listContainers()
                guard let self, token == pane.connectToken else { return }
                pane.containers = containers
                Self.rememberDirectory(of: account, from: provider)
                // Which pane is active may have changed since this began.
                if pane === self.activePane { self.sidebar.setContainers(containers) }
                // Prefer the container the user was last in; the saved container may
                // no longer exist, in which case fall back to the first.
                let restoreTarget = pane.pendingRestoreLocation.flatMap { location in
                    containers.first { $0.name == location.container }
                }
                if restoreTarget == nil { pane.pendingRestoreLocation = nil }
                if let container = restoreTarget ?? containers.first {
                    self.open(container, in: pane)
                    if pane === self.activePane { self.sidebar.show(selected: container) }
                } else {
                    content.showMessage(account.kind == .azureBlob
                        ? String(localized: "No containers in “\(account.name)”.")
                        : String(localized: "No buckets in “\(account.name)”."))
                }
            } catch {
                guard token == pane.connectToken else { return }
                let message = StorageErrorText.message(for: error, kind: account.kind)
                pane.neededSignIn = SignIn.offered(for: error, kind: account.kind, name: account.name)
                let signsIn = pane.neededSignIn != nil
                content.showMessage(
                    String(localized: "Couldn\u{2019}t connect to \u{201C}\(account.name)\u{201D}.\n\n\(signsIn ? message.summary : message.full)"),
                    action: signsIn ? .signIn : .tryAgain
                )
            }
        }
    }

    /// Ties an Azure account to the sign-in that just opened it, so that selecting another
    /// in Terminal doesn't lose it.
    private static func rememberDirectory(of account: ProviderAccount, from provider: any StorageProvider) {
        guard account.kind == .azureBlob, let azure = provider as? AzureBlobProvider, AzureDirectoryStore().directory(for: account.name) == nil else { return }
        Task {
            if let directory = await azure.directory() { AzureDirectoryStore().save(directory, for: account.name) }
        }
    }
}

// MARK: - Panes

extension BrowserSplitViewController {
    static let onePaneWidth: CGFloat = 400

    var otherPane: BrowserPane? { panes.first { $0 !== activePane } }

    private func wire(_ pane: BrowserPane) {
        let content = pane.content
        content.onActivate = { [weak self, weak pane] in
            if let self, let pane { self.activate(pane) }
        }
        content.onClose = { [weak self, weak pane] in
            if let self, let pane { self.close(pane) }
        }
        content.onSelectionChange = { [weak self, weak pane] objects in
            guard let self, let pane, pane === self.activePane else { return }
            self.inspector.present(objects: objects, provider: pane.provider, containerName: pane.containerName)
            // Finder keeps the open Quick Look panel following the selection.
            self.refreshQuickLookForSelection()
        }
        content.onDropObjects = { [weak self, weak pane] objects, location in
            if let self, let pane { self.copyObjects(objects, to: location, in: pane) }
        }
        content.onDropFiles = { [weak self, weak pane] urls, location in
            guard let self, let provider = pane?.provider else { return }
            self.startUpload(sources: urls, to: location, provider: provider)
        }
        content.onFilterCleared = { [weak self, weak pane] in
            if let self, pane === self.activePane { self.onFilterChange?("") }
        }
        content.onLocationChange = { [weak self, weak pane] location in
            guard let self, let pane else { return }
            if let location, !pane.isNavigatingHistory, !pane.content.isFocusMove {
                // Back/Forward set the location themselves; recording that would both
                // duplicate the entry and wipe the forward stack. Arrowing between open
                // columns is a focus move, not a visit, so it stays out of history too.
                pane.history.record(location)
            }
            if location != nil { (NSApp.delegate as? AppDelegate)?.scheduleSessionSave() }
            guard pane === self.activePane else { return }
            // Finder titles a window with the folder you're looking at; track it so
            // the Window menu lists distinguishable entries.
            self.updateWindowTitle(for: location)
            guard let location else { return }
            StrataDefaults.lastLocation = location
            self.uploadWaitingDockFiles()
        }
    }

    /// Whichever pane has the keyboard is the active one, however it got there: a click, Tab,
    /// or VoiceOver.
    private func followFocus() {
        guard focusObservation == nil, let window = view.window else { return }
        focusObservation = window.observe(\.firstResponder) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let focused = window.firstResponder as? NSView,
                      let pane = self.panes.first(where: { focused.isDescendant(of: $0.content.view) }) else { return }
                self.activate(pane)
            }
        }
    }

    /// Points the rest of the window at `pane`.
    func activate(_ pane: BrowserPane) {
        guard pane !== activePane, panes.contains(where: { $0 === pane }) else { return }
        let previous = activePane
        activePane = pane
        // The keyboard comes too, or Delete would be about one pane and typing the other.
        if let focused = view.window?.firstResponder as? NSView, focused.isDescendant(of: previous.content.view) {
            pane.content.focus()
        }
        showActivePane()
    }

    private func showActivePane() {
        let pane = activePane
        for other in panes { other.content.standing = panes.count == 1 ? .alone : other === pane ? .active : .inactive }
        sidebar.currentAccount = pane.account
        if sidebar.containers != pane.containers || pane.account == nil { sidebar.setContainers(pane.containers) }
        sidebar.show(selected: pane.containerName.map { StorageContainer(name: $0) })
        browseModeControl.selectedSegment = pane.content.mode.rawValue
        updateWindowTitle(for: pane.content.location)
        inspector.present(objects: pane.content.selection, provider: pane.provider, containerName: pane.containerName)
        refreshQuickLookForSelection()
        onFilterChange?(pane.content.filterText)
        view.window?.toolbar?.validateVisibleItems()
        if let account = pane.account {
            StrataDefaults.lastAccount = account
            StrataDefaults.lastLocation = pane.content.location
        }
    }

    /// Opens a second pane where the first one is, or closes whichever isn't active.
    @objc func toggleSecondPane(_ sender: Any?) {
        if let other = otherPane {
            close(other)
            return
        }
        let first = activePane
        let second = addPane()
        second.content.mode = first.content.mode
        second.account = first.account
        second.provider = first.provider
        second.containers = first.containers
        if let provider = first.provider { second.content.reset(for: provider) }
        if let location = first.content.location {
            second.containerName = location.container
            second.content.location = location
        }
        // The new one's empty of selection and ready to go somewhere else.
        activePane = second
        second.content.focus()
        splitViewItems[1].minimumThickness = PanesViewController.minimumPaneWidth * 2 + 1
        showActivePane()
        (NSApp.delegate as? AppDelegate)?.scheduleSessionSave()
    }

    /// Closes one of two panes, leaving the other the whole width and the keyboard.
    func close(_ pane: BrowserPane) {
        guard panes.count > 1, let remaining = panes.first(where: { $0 !== pane }) else { return }
        activate(remaining)
        pane.cancelPendingWork()
        panes = [remaining]
        panesController.show([remaining.content])
        splitViewItems[1].minimumThickness = Self.onePaneWidth
        showActivePane()
        (NSApp.delegate as? AppDelegate)?.scheduleSessionSave()
    }

    private func addPane() -> BrowserPane {
        let pane = BrowserPane()
        wire(pane)
        panes.append(pane)
        panesController.show(panes.map(\.content))
        pane.content.showsPathBar = content.showsPathBar
        followFocus()
        return pane
    }

    @objc func switchPane(_ sender: Any?) {
        guard let other = otherPane else { NSSound.beep(); return }
        activate(other)
        other.content.focus()
    }

    /// Copies the selection to the folder the other pane is showing.
    @objc func copyToOtherPane(_ sender: Any?) {
        guard let account = activePane.account, let container = content.selectedContainerName, !content.selection.isEmpty,
              let other = otherPane, let location = other.content.location else { NSSound.beep(); return }
        copyObjects(content.selection.map { ObjectDrag(account: account, container: container, object: $0) }, to: location, in: other)
    }

    private func reopen(_ tab: BrowserSession.Tab) {
        setBrowseMode(BrowseMode(rawValue: tab.mode) ?? .list)
        connect(account: tab.account, restoring: tab.location)
        guard let second = tab.second else { return }
        let first = activePane
        let pane = addPane()
        pane.content.mode = BrowseMode(rawValue: second.mode) ?? .list
        connect(account: second.account, restoring: second.location, in: pane)
        activePane = first
        splitViewItems[1].minimumThickness = PanesViewController.minimumPaneWidth * 2 + 1
        showActivePane()
    }
}

// MARK: - QLPreviewPanelController

/// The shared Quick Look panel finds its controller by walking the responder chain,
/// which is why these live on the split view controller rather than on
/// `QuickLookController` — the panel would never find that object.
extension BrowserSplitViewController {

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    // Quick Look calls these on the main thread, but they're declared nonisolated,
    // and Swift 6 warns (and a later language mode will refuse) about touching the
    // panel's main-actor properties from them without saying so.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = quickLook
            panel.delegate = quickLook
            // Taking the panel over from another window: show this window's selection,
            // rather than nothing.
            if !quickLook.hasItem { refreshQuickLookForSelection() }
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            // The window taking over may already have put itself in.
            guard panel.dataSource === quickLook else { return }
            panel.dataSource = nil
            panel.delegate = nil
        }
    }
}
