import AppKit
import UniformTypeIdentifiers

/// Which browse layout the middle pane shows.
enum BrowseMode: Int, Sendable {
    case list = 0
    case columns = 1
}

/// Hosts both browse surfaces — the sortable list and the Finder-style Miller
/// columns — in the middle split pane, and presents a single interface to the
/// coordinator so switching modes is transparent. The two share the inspector
/// preview via `onSelectionChange`. Mode switches carry the current location
/// across so you stay where you were.
@MainActor
final class BrowserContentViewController: NSViewController {

    let list = ObjectListViewController()
    let columns = ColumnBrowserViewController()

    /// Finder-style path bar at the window bottom, shared by both views.
    private let pathBar = NSPathControl()
    private let pathBarSeparator = NSBox()
    /// "2 of 40 selected", at the end of the path bar, where the Finder's status bar has it.
    private let statusLabel = NSTextField(labelWithString: "")
    private let folderPathIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(for: .folder)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }()

    // MARK: - Shared inputs / outputs

    var provider: (any StorageProvider)? {
        didSet {
            list.provider = provider
            columns.provider = provider
        }
    }

    /// Only what the view on screen reports: the other may still be finishing a load.
    var onSelectionChange: (([StorageObject]) -> Void)? {
        didSet {
            list.onSelectionChange = { [weak self] in self?.report($0, from: .list) }
            columns.onSelectionChange = { [weak self] in self?.report($0, from: .columns) }
        }
    }

    private func report(_ selection: [StorageObject], from source: BrowseMode) {
        updateStatus()
        if source == mode { onSelectionChange?(selection) }
    }

    /// How much is here. While a long listing is still coming in it counts up, which is the
    /// only sign that there's more on the way once the first rows are showing.
    private func updateStatus() {
        if let notice {
            statusLabel.stringValue = notice
            return
        }
        let showing = mode == .list ? list.isShowingRows : columns.isShowingRows
        statusLabel.stringValue = !showing ? "" : BrowseStatus.text(
            count: mode == .list ? list.itemCount : columns.itemCount,
            selected: mode == .list ? list.selectedObjects().count : columns.selectedCount,
            isLoading: mode == .list ? list.isLoading : columns.isLoading
        )
    }

    var statusText: String { statusLabel.stringValue }

    /// Files dropped onto either view, with the folder they were dropped into.
    var onDropFiles: (([URL], BrowserLocation) -> Void)? {
        didSet {
            list.onDropFiles = onDropFiles
            columns.onDropFiles = onDropFiles
        }
    }

    var onDropObjects: (([ObjectDrag], BrowserLocation) -> Void)? {
        didSet {
            list.onDropObjects = onDropObjects
            columns.onDropObjects = onDropObjects
        }
    }

    /// Edits the one selected name in place.
    func beginRename(commit: @escaping (StorageObject, String) -> Bool) -> Bool {
        mode == .list ? list.beginRename(commit: commit) : columns.beginRename(commit: commit)
    }

    /// Something to say for a moment where the item count goes, for work that has nowhere
    /// else to show itself. Nil to stop.
    func showNotice(_ text: String?, for duration: Duration? = nil) {
        noticeTimer?.cancel()
        notice = text
        updateStatus()
        guard let duration, text != nil else { return }
        noticeTimer = Task { [weak self] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { self?.showNotice(nil) }
        }
    }

    private var notice: String?
    private var noticeTimer: Task<Void, Never>?

    /// Fired when the browse location changes on the active surface, so the window
    /// title can track it the way a Finder window does.
    var onLocationChange: ((BrowserLocation?) -> Void)?

    // MARK: - Selection (shared by the Download commands)

    /// The real blobs (not folders) selected on the active surface.
    var downloadableSelection: [StorageObject] {
        mode == .list ? list.downloadableSelection : columns.downloadableSelection
    }

    /// Everything selected on the active surface, folders included. Delete acts on this
    /// rather than on `downloadableSelection`, which is blobs only.
    var selection: [StorageObject] {
        mode == .list ? list.selectedObjects() : columns.selection
    }

    /// The container the current selection lives in.
    var selectedContainerName: String? {
        mode == .list ? list.location?.container : columns.selectedContainerName
    }

    /// A single selected folder, if there is one — what "Add to Sidebar" saves.
    var selectedFolder: StorageObject? {
        mode == .list ? list.selectedFolder : columns.selectedFolder
    }

    /// The selected row in screen coordinates, for Quick Look's zoom animation.
    var selectedRowScreenRect: NSRect? {
        mode == .list ? list.selectedRowScreenRect : columns.selectedRowScreenRect
    }

    /// True while the current location change is the columns view moving focus
    /// between already-open columns, rather than a navigation somewhere new.
    var isFocusMove: Bool {
        mode == .columns && columns.isFocusMove
    }

    /// Replays a key event into the active surface, so arrow keys keep moving the
    /// selection while the Quick Look panel holds keyboard focus.
    func forwardKeyDown(_ event: NSEvent) {
        switch mode {
        case .list: list.forwardKeyDown(event)
        case .columns: columns.forwardKeyDown(event)
        }
    }

    // MARK: - Mode

    var mode: BrowseMode = .list {
        didSet {
            guard mode != oldValue else { return }
            applyMode(carrying: oldValue == .list ? list.location : columns.location)
            // The other view has a selection of its own, or none.
            onSelectionChange?(selection)
            updateStatus()
        }
    }

    /// The active surface's current location.
    var location: BrowserLocation? {
        get { mode == .list ? list.location : columns.location }
        set { apply(location: newValue, to: mode) }
    }

    var canNavigateUp: Bool { mode == .list ? list.canNavigateUp : columns.canNavigateUp }

    func navigateUp() {
        switch mode {
        case .list: list.navigateUp()
        case .columns: columns.navigateUp()
        }
    }

    func reload() {
        switch mode {
        case .list: list.reload()
        case .columns: columns.reload()
        }
    }

    /// Catches up with writes to `keys`, listing again only what they changed, and selects
    /// `revealed` if it's there.
    func reload(showing keys: [String], revealing revealed: String? = nil) {
        switch mode {
        case .list:
            if let revealed, let prefix = list.location?.prefix, CopyPlanning.parent(of: revealed) == prefix {
                list.reloadSelecting(key: revealed)
            } else if let prefix = list.location?.prefix, keys.contains(where: { $0.hasPrefix(prefix) }) { list.reload() }
        case .columns:
            columns.pendingSelectKey = revealed
            columns.reload(showing: keys)
        }
    }

    /// Forgets the last account in both views, so neither can bring its rows back.
    func reset(for provider: any StorageProvider) {
        self.provider = provider
        list.location = nil
        columns.reset()
        updatePathBar(for: nil)
    }

    func copyNames() { mode == .list ? list.copyName(nil) : columns.copyNames() }
    func copyPaths() { mode == .list ? list.copyPath(nil) : columns.copyPaths() }
    func copyURLs() { mode == .list ? list.copyURL(nil) : columns.copyURLs() }

    func cancelLoading() {
        list.cancelLoading()
        columns.reset()
    }

    /// Moves the keyboard to the rows; false when there are none.
    func focusResults() -> Bool {
        mode == .list ? list.focusRows() : columns.focusFilteredRows()
    }

    func openSelection() {
        switch mode {
        case .list: list.openSelection()
        case .columns: columns.openSelection()
        }
    }

    // MARK: - Sorting (shared across both views)

    private(set) var sort = StrataDefaults.sort {
        didSet { StrataDefaults.sort = sort }
    }

    /// From a menu / context "Sort By" command: pick the field (toggling direction if
    /// it's already the sort field), and apply to both views.
    func setSort(_ key: SortKey) {
        if sort.key == key {
            sort.ascending.toggle()
        } else {
            sort = BrowseSort(key: key, ascending: true)
        }
        list.applySort(sort)
        columns.applySort(sort)
    }

    /// From a list column-header click: adopt that sort and keep the columns view in
    /// step (the list already re-sorted itself).
    private func handleListSortChange(_ newSort: BrowseSort) {
        sort = newSort
        columns.applySort(sort)
    }

    /// What's shown instead of a folder, in whichever view is chosen.
    private var message: (text: String, canTryAgain: Bool)?

    func showMessage(_ text: String, canTryAgain: Bool = false) {
        message = (text, canTryAgain)
        list.showMessage(text, canTryAgain: canTryAgain)
        columns.showMessage(text, canTryAgain: canTryAgain)
    }

    // MARK: - View

    override func loadView() {
        let root = PaneView()
        root.onClick = { [weak self] in self?.onActivate?() }
        view = root

        addChild(list)
        addChild(columns)

        // Content area (list / columns) fills above the path bar.
        let contentContainer = NSView()
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        for child in [list.view, columns.view] {
            child.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(child)
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                child.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            ])
        }
        columns.view.isHidden = true   // list is the default surface

        configurePathBar()

        barBackground.boxType = .custom
        barBackground.borderWidth = 0
        barBackground.cornerRadius = 0
        barBackground.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(barBackground)
        view.addSubview(contentContainer)
        view.addSubview(pathBarSeparator)
        view.addSubview(pathBar)
        view.addSubview(statusLabel)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        // A long path gives way to it, being shown in the title bar as well.
        pathBar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathBar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        list.onCountChange = { [weak self] in self?.updateStatus() }
        columns.onCountChange = { [weak self] in self?.updateStatus() }

        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: view.topAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pathBarSeparator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pathBarSeparator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pathBarSeparator.bottomAnchor.constraint(equalTo: pathBar.topAnchor),

            barBackground.topAnchor.constraint(equalTo: pathBarSeparator.bottomAnchor),
            barBackground.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            barBackground.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            barBackground.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            pathBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            pathBar.trailingAnchor.constraint(equalTo: statusLabel.leadingAnchor, constant: -8),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            statusLabel.centerYAnchor.constraint(equalTo: pathBar.centerYAnchor),
            pathBar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
            pathBar.heightAnchor.constraint(equalToConstant: 20),
        ])
        aboveBar = contentContainer.bottomAnchor.constraint(equalTo: pathBarSeparator.topAnchor)
        toBottom = contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        showsPathBar = !StrataDefaults.hidesPathBar

        // Both surfaces report location changes to the one shared path bar, and on to
        // the coordinator so the window title follows.
        list.onLocationChange = { [weak self] location in
            if self?.mode == .list { self?.handleLocationChange(location) }
        }
        columns.onLocationChange = { [weak self] location in
            if self?.mode == .columns { self?.handleLocationChange(location) }
        }

        // A list header click updates the shared sort so the columns view + menus follow.
        list.onSortChange = { [weak self] newSort in self?.handleListSortChange(newSort) }

        // Restore the persisted sort into both surfaces (drives the list's header
        // indicator and the columns ordering) before any data loads.
        list.applySort(sort)
        columns.applySort(sort)
    }

    private func configurePathBar() {
        pathBar.pathStyle = .standard
        pathBar.target = self
        pathBar.action = #selector(pathBarClicked(_:))
        pathBar.focusRingType = .none
        pathBar.font = .systemFont(ofSize: 11)
        pathBar.setAccessibilityLabel(String(localized: "Path"))
        pathBar.translatesAutoresizingMaskIntoConstraints = false

        let menu = NSMenu()
        let copyItem = NSMenuItem(title: String(localized: "Copy Path"), action: #selector(copyPathBarPath(_:)), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        pathBar.menu = menu

        pathBarSeparator.boxType = .separator
        pathBarSeparator.translatesAutoresizingMaskIntoConstraints = false
    }

    // MARK: - Panes

    /// Something happened here that ought to make this the window's active pane.
    var onActivate: (() -> Void)?

    enum Standing { case alone, active, inactive }

    /// With two panes, each says which account it's in, and the active one's path bar is
    /// tinted: the title bar can only speak for one of them.
    var standing = Standing.alone {
        didSet {
            guard standing != oldValue else { return }
            barBackground.fillColor = standing == .active ? .controlAccentColor.withAlphaComponent(0.18) : .clear
            pathBar.alphaValue = standing == .inactive ? 0.6 : 1
            view.setAccessibilityElement(standing != .alone)
            view.setAccessibilityRole(.group)
            view.setAccessibilityLabel(standing == .active ? String(localized: "Active pane") : String(localized: "Other pane"))
            updatePathBar(for: location)
        }
    }
    private let barBackground = NSBox()
    /// Drawn into a square, which is the shape the path control stretches icons to.
    private let accountPathIcon: NSImage = {
        let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { square in
            guard let cloud = NSImage(systemSymbolName: "cloud", accessibilityDescription: nil) else { return false }
            let scale = square.width / max(cloud.size.width, cloud.size.height)
            let size = NSSize(width: cloud.size.width * scale, height: cloud.size.height * scale)
            cloud.draw(in: NSRect(x: (square.width - size.width) / 2, y: (square.height - size.height) / 2, width: size.width, height: size.height))
            return true
        }
        icon.isTemplate = true
        return icon
    }()

    /// Puts the keyboard here, without selecting anything.
    func focus() {
        if !(mode == .list ? list.focus() : columns.focus()) { view.window?.makeFirstResponder(view) }
    }

    // MARK: - Path bar

    private var aboveBar: NSLayoutConstraint?
    private var toBottom: NSLayoutConstraint?

    var showsPathBar = true {
        didSet {
            pathBar.isHidden = !showsPathBar
            barBackground.isHidden = !showsPathBar
            pathBarSeparator.isHidden = !showsPathBar
            statusLabel.isHidden = !showsPathBar
            // One off before the other on, so they never disagree.
            (showsPathBar ? toBottom : aboveBar)?.isActive = false
            (showsPathBar ? aboveBar : toBottom)?.isActive = true
        }
    }

    /// Fans one surface's location change out to the shared chrome: the path bar
    /// here, and the window title via the coordinator.
    private func handleLocationChange(_ location: BrowserLocation?) {
        // A Find filters the folder it was typed in. Going somewhere else ends it, as
        // it would be odd for "report" to follow you into every folder you open.
        if !filterText.isEmpty {
            filterText = ""
            onFilterCleared?()
        }
        updatePathBar(for: location)
        onLocationChange?(location)
    }

    // MARK: - Find

    /// The toolbar search field's text, applied to whichever view is showing.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            list.filterText = mode == .list ? filterText : ""
            columns.applyFilter(mode == .columns ? filterText : "")
        }
    }

    /// Called when navigation clears the filter, so the search field can empty too.
    var onFilterCleared: (() -> Void)?

    private func updatePathBar(for location: BrowserLocation?) {
        guard let location else {
            pathBar.pathItems = []
            return
        }
        var items: [NSPathControlItem] = []
        if standing != .alone, let provider {
            let account = NSPathControlItem()
            account.title = provider.account.name
            account.image = accountPathIcon
            items.append(account)
        }
        let root = NSPathControlItem()
        root.title = location.container
        root.image = folderPathIcon
        items.append(root)
        for segment in location.segments {
            let item = NSPathControlItem()
            item.title = segment.isEmpty ? "/" : segment
            item.image = folderPathIcon
            items.append(item)
        }
        pathBar.pathItems = items
    }

    @objc private func pathBarClicked(_ sender: NSPathControl) {
        onActivate?()
        guard let location = self.location, let clicked = sender.clickedPathItem,
              let index = depth(of: clicked) else { return }
        // index 0 is the container root (empty prefix); index i keeps the first i segments.
        let newPrefix = index == 0 ? "" : location.segments[0..<index].map { $0 + "/" }.joined()
        guard newPrefix != location.prefix else { return }
        self.location = BrowserLocation(container: location.container, prefix: newPrefix)
    }

    /// 0 for the container, or for the account before it, then 1 for the first folder in it.
    private func depth(of item: NSPathControlItem) -> Int? {
        pathBar.pathItems.firstIndex(of: item).map { max(0, $0 - (standing == .alone ? 0 : 1)) }
    }

    /// Copy the full path (container/prefix…) up to the right-clicked segment, or the
    /// whole current path — Finder's "Copy as Pathname".
    @objc private func copyPathBarPath(_ sender: Any?) {
        guard let location = self.location else { return }
        let segments = location.segments
        let count: Int
        if let clicked = pathBar.clickedPathItem, let index = depth(of: clicked) {
            count = index
        } else {
            count = segments.count
        }
        let path = ([location.container] + segments.prefix(count)).joined(separator: "/")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    // MARK: - Mode plumbing

    private func applyMode(carrying carried: BrowserLocation?) {
        list.view.isHidden = (mode != .list)
        columns.view.isHidden = (mode != .columns)
        apply(location: carried, to: mode)
    }

    private func apply(location: BrowserLocation?, to mode: BrowseMode) {
        switch mode {
        case .list:
            if list.location != location { list.location = location }
        case .columns:
            if let location {
                columns.show(location)
            } else if let message {
                columns.showMessage(message.text, canTryAgain: message.canTryAgain)
            } else {
                columns.showNoAccount()
            }
        }
    }
}
