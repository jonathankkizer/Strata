import AppKit

/// Reference-type outline nodes so NSOutlineView has stable item identity.
private final class SidebarGroup: NSObject {
    enum Kind { case favorites, containers }
    let kind: Kind
    /// Mutable because the containers group is titled in the connected provider's
    /// vocabulary — "Containers" on Azure, "Buckets" on S3.
    var title: String
    var children: [NSObject]

    init(kind: Kind, title: String, children: [NSObject]) {
        self.kind = kind
        self.title = title
        self.children = children
    }
}

private final class SidebarContainerNode: NSObject {
    let container: StorageContainer
    init(_ container: StorageContainer) { self.container = container }
}

private final class SidebarFavoriteNode: NSObject {
    let favorite: Favorite
    init(_ favorite: Favorite) { self.favorite = favorite }
}

/// An outline view that surfaces what the source list needs and `NSOutlineView` keeps to
/// itself: Return to rename the selected favorite, and holding a drag over a row to open it.
final class SidebarOutlineView: NSOutlineView, NSSpringLoadingDestination {
    var onReturn: (() -> Void)?

    // MARK: Spring-loading

    var spring = SpringLoadedRow()

    func springLoadingEntered(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions {
        spring.options(over: row(at: convert(draggingInfo.draggingLocation, from: nil)))
    }
    func springLoadingUpdated(_ draggingInfo: any NSDraggingInfo) -> NSSpringLoadingOptions {
        springLoadingEntered(draggingInfo)
    }
    func springLoadingExited(_ draggingInfo: any NSDraggingInfo) { spring.leave() }
    func springLoadingActivated(_ activated: Bool, draggingInfo: any NSDraggingInfo) {
        if activated { spring.open() }
    }
    func springLoadingHighlightChanged(_ draggingInfo: any NSDraggingInfo) {}

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76, let onReturn {   // Return, Enter
            onReturn()
            return
        }
        super.keyDown(with: event)
    }
}

/// Source-list sidebar: the user's saved places on top, then the connected account's
/// containers — the same shape as the Finder's Favorites over Locations.
@MainActor
final class ContainerSidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {

    var onSelectContainer: ((StorageContainer) -> Void)?
    /// A saved place was chosen. The coordinator decides whether that means
    /// reconnecting to another account first.
    var onSelectFavorite: ((Favorite) -> Void)?
    /// The row already selected was clicked again: go back to the top of that place.
    var onReselect: ((BrowserLocation) -> Void)?
    /// Files were dropped onto a saved place or a container: upload them there.
    var onDropFiles: (([URL], BrowserLocation) -> Void)?
    /// Objects from elsewhere in Strata, dropped likewise.
    var onDropObjects: (([ObjectDrag], BrowserLocation) -> Void)?
    private let drop = StorageDrop()
    /// The account currently connected, so dragged-in folders can be attributed and
    /// drops onto other accounts' favorites refused.
    var currentAccount: ProviderAccount?

    private let outlineView = SidebarOutlineView()
    private let scrollView = NSScrollView()

    private let favoritesGroup = SidebarGroup(kind: .favorites, title: String(localized: "Favorites"), children: [])
    private let containersGroup = SidebarGroup(kind: .containers, title: String(localized: "Containers"), children: [])
    /// Only the groups currently shown. The Favorites group is omitted when empty
    /// rather than left as a dead header.
    private var groups: [SidebarGroup] = []

    private var suppressSelectionCallback = false

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("container"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.rowSizeStyle = .default
        outlineView.floatsGroupRows = false
        outlineView.indentationPerLevel = 14
        outlineView.autoresizesOutlineColumn = false
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.focusRingType = .none
        outlineView.setAccessibilityLabel(String(localized: "Places"))
        outlineView.onReturn = { [weak self] in self?.beginRenamingSelectedFavorite() }
        outlineView.menu = NSMenu()
        outlineView.menu?.delegate = self
        outlineView.target = self
        outlineView.action = #selector(rowClicked(_:))
        // Held over a place, a drag opens it, so files can be dropped further in.
        outlineView.spring.canOpen = { [weak self] row in self?.uploadLocation(for: self?.outlineView.item(atRow: row)) != nil }
        outlineView.spring.onOpen = { [weak self] row in self?.select(row: row) }

        // Accept places dragged in from the browse surfaces (and from the container
        // list), plus files dropped onto a saved place to upload there.
        outlineView.registerForDraggedTypes([.strataLocation] + StorageDrop.types)
        // Copy to save a place, move to reorder the ones already saved.
        outlineView.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        // A scroller only when there is something to scroll to. Without this the bar
        // sits there permanently for anyone running "Always show scroll bars" — a
        // handful of favourites in a full-height sidebar has nothing to scroll, and a
        // scroller that can't move is just a stripe down the edge of the app.
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        // The sidebar material, installed explicitly.
        //
        // `.sourceList` styling on the outline view doesn't paint a background — it
        // expects to sit on a sidebar material and draws its rows and selection to suit.
        // With the scroll view as this controller's root view and `drawsBackground` off,
        // nothing supplied that material: measured on a running window, every
        // `NSVisualEffectView` in the hierarchy began to the *right* of the sidebar, so
        // the sidebar was bare window background and the titlebar above it had nothing
        // distinct to blend with. That flatness is what made the toolbar read as one
        // undifferentiated strip.
        //
        // `.behindWindow` blending is what makes a sidebar translucent over the desktop,
        // and following the window's active state is what dims it when the window is
        // not frontmost — both are what people read as "this is a sidebar".
        let backdrop = NSVisualEffectView()
        backdrop.material = .sidebar
        backdrop.blendingMode = .behindWindow
        backdrop.state = .followsWindowActiveState
        backdrop.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: backdrop.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
        ])

        view = backdrop

        NotificationCenter.default.addObserver(
            self, selector: #selector(favoritesChanged), name: .favoritesDidChange, object: nil
        )
        rebuildGroups()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Content

    /// The containers listed now, in order.
    var containers: [StorageContainer] {
        containersGroup.children.compactMap { ($0 as? SidebarContainerNode)?.container }
    }

    func setContainers(_ containers: [StorageContainer]) {
        containersGroup.children = containers.map(SidebarContainerNode.init)
        // Calling an S3 user's buckets "containers" is the kind of small wrongness that
        // makes an app feel like it was built for somebody else.
        containersGroup.title = (currentAccount?.kind ?? .azureBlob) == .azureBlob
            ? String(localized: "Containers")
            : String(localized: "Buckets")
        rebuildGroups()
    }

    @objc private func favoritesChanged() {
        rebuildGroups()
    }

    private func rebuildGroups() {
        favoritesGroup.children = FavoritesStore.shared.favorites.map(SidebarFavoriteNode.init)

        // Preserve the selected row across a reload, so adding, renaming or moving a
        // favorite doesn't leave nothing highlighted.
        let selected = outlineView.item(atRow: outlineView.selectedRow)
        let selectedContainer = (selected as? SidebarContainerNode)?.container
        let selectedFavorite = (selected as? SidebarFavoriteNode)?.favorite.id

        groups = favoritesGroup.children.isEmpty ? [containersGroup] : [favoritesGroup, containersGroup]

        suppressSelectionCallback = true
        outlineView.reloadData()
        groups.forEach { outlineView.expandItem($0) }
        let node = (containersGroup.children + favoritesGroup.children).first { node in
            switch node {
            case let node as SidebarContainerNode: return node.container == selectedContainer
            case let node as SidebarFavoriteNode: return node.favorite.id == selectedFavorite
            default: return false
            }
        }
        if let node { select(row: outlineView.row(forItem: node)) }
        suppressSelectionCallback = false
    }

    private func select(row: Int) {
        guard row >= 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    /// The place the selected row stands for. For tests; the outline view is private.
    var selectedPlace: String? {
        switch outlineView.item(atRow: outlineView.selectedRow) {
        case let node as SidebarContainerNode: return node.container.name
        case let node as SidebarFavoriteNode: return node.favorite.displayName
        default: return nil
        }
    }

    func select(favorite id: UUID) {
        guard let node = favoritesGroup.children.first(where: { ($0 as? SidebarFavoriteNode)?.favorite.id == id }) else { return }
        select(row: outlineView.row(forItem: node))
    }

    /// Set when a click changes the selection. That click sends the action as well, and
    /// going there twice would load the folder twice.
    private var clickChangedSelection = false

    @objc private func rowClicked(_ sender: Any?) {
        defer { clickChangedSelection = false }
        guard outlineView.clickedRow >= 0, !clickChangedSelection else { return }
        reselect(row: outlineView.clickedRow)
    }

    private func reselect(row: Int) {
        let item = outlineView.item(atRow: row)
        if let favorite = (item as? SidebarFavoriteNode)?.favorite, favorite.account != currentAccount {
            onSelectFavorite?(favorite)
        } else if let location = uploadLocation(for: item) {
            onReselect?(location)
        }
    }

    /// Clicks the selected row again, for tests.
    func clickSelectedRow() { reselect(row: outlineView.selectedRow) }

    /// Selects a container programmatically (used to auto-select the first one on
    /// connect); fires `onSelectContainer`.
    func select(_ container: StorageContainer) {
        guard let node = containersGroup.children
            .compactMap({ $0 as? SidebarContainerNode })
            .first(where: { $0.container == container }) else { return }
        outlineView.expandItem(containersGroup)
        select(row: outlineView.row(forItem: node))
    }

    /// Highlights a container that's already open, or nothing, without going there. A
    /// favorite for the same account's container stays highlighted.
    func show(selected container: StorageContainer?) {
        if let favorite = (outlineView.item(atRow: outlineView.selectedRow) as? SidebarFavoriteNode)?.favorite,
           favorite.account == currentAccount, favorite.container == container?.name { return }
        suppressSelectionCallback = true
        defer { suppressSelectionCallback = false }
        if let container { select(container) }
        if (outlineView.item(atRow: outlineView.selectedRow) as? SidebarContainerNode)?.container != container { outlineView.deselectAll(nil) }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        switch item {
        case nil: return groups.count
        case let group as SidebarGroup: return group.children.count
        default: return 0
        }
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let group = item as? SidebarGroup else { return groups[index] }
        return group.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is SidebarGroup
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        item is SidebarGroup
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is SidebarContainerNode || item is SidebarFavoriteNode
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? SidebarGroup {
            // Title case, as sidebars have had since Big Sur; all-caps headers are the
            // older look.
            return groupCell(text: group.title)
        }
        if let node = item as? SidebarContainerNode {
            return containerCell(text: node.container.name)
        }
        if let node = item as? SidebarFavoriteNode {
            return favoriteCell(for: node.favorite)
        }
        return nil
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionCallback else { return }
        clickChangedSelection = [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(NSApp.currentEvent?.type)
        let row = outlineView.selectedRow
        guard row >= 0 else { return }
        switch outlineView.item(atRow: row) {
        case let node as SidebarContainerNode:
            onSelectContainer?(node.container)
        case let node as SidebarFavoriteNode:
            onSelectFavorite?(node.favorite)
        default:
            break
        }
    }

    // MARK: - Drag out

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        if let node = item as? SidebarFavoriteNode {
            // Carries its own id so a drop back inside Favorites reorders.
            return LocationDrag(
                account: node.favorite.account,
                location: node.favorite.location,
                favoriteID: node.favorite.id
            ).pasteboardItem()
        }
        if let node = item as? SidebarContainerNode, let account = currentAccount {
            return LocationDrag(
                account: account,
                location: BrowserLocation(container: node.container.name, prefix: "")
            ).pasteboardItem()
        }
        return nil
    }

    // MARK: - Drop

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        // Files onto a saved place or a container: upload there. Only "on" a row, and
        // only for the account we are actually connected to.
        if let urls = fileURLs(on: info.draggingPasteboard), !urls.isEmpty {
            guard index == NSOutlineViewDropOnItemIndex, uploadLocation(for: item) != nil else { return [] }
            return .copy
        }

        if let location = copyDestination(for: info, over: item, childIndex: index), let currentAccount {
            return ObjectDrag.canDrop(drop.objects(in: info), at: location, in: currentAccount) ? .copy : []
        }

        guard let drag = LocationDrag.read(from: info.draggingPasteboard) else { return [] }
        if drag.favoriteID == nil,
           FavoritesStore.shared.contains(account: drag.account, location: drag.location) { return [] }

        // With nothing saved yet there's no Favorites section to aim at, so the top of
        // the sidebar stands in for it.
        if favoritesGroup.children.isEmpty {
            outlineView.setDropItem(nil, dropChildIndex: 0)
            return .copy
        }
        guard let gap = favoritesGap(for: item, childIndex: index) else { return [] }
        outlineView.setDropItem(favoritesGroup, dropChildIndex: gap)
        return drag.favoriteID == nil ? .copy : .move
    }

    /// Where among the favorites a place held over `item` would go; nil outside the
    /// section. Over a row it goes in front of that row, so there's no dead zone between
    /// one gap and the next.
    private func favoritesGap(for item: Any?, childIndex index: Int) -> Int? {
        let end = favoritesGroup.children.count
        switch item {
        case nil:
            return end
        case let group as SidebarGroup where group.kind == .favorites:
            return index == NSOutlineViewDropOnItemIndex ? end : index
        case let node as SidebarFavoriteNode:
            return favoritesGroup.children.firstIndex(of: node)
        default:
            return nil
        }
    }

    /// Where objects dragged over a row would be copied to. A folder over the favorites is
    /// being saved there instead, so only a container or bucket takes those.
    private func copyDestination(for info: any NSDraggingInfo, over item: Any?, childIndex index: Int) -> BrowserLocation? {
        guard index == NSOutlineViewDropOnItemIndex, ObjectDrag.isOn(info.draggingPasteboard) else { return nil }
        if item is SidebarFavoriteNode, info.draggingPasteboard.availableType(from: [.strataLocation]) != nil { return nil }
        return uploadLocation(for: item)
    }

    /// Where files dropped on a sidebar row go; nil for a row that can't take them.
    private func uploadLocation(for item: Any?) -> BrowserLocation? {
        switch item {
        case let node as SidebarFavoriteNode where node.favorite.account == currentAccount:
            return node.favorite.location
        case let node as SidebarContainerNode:
            return BrowserLocation(container: node.container.name, prefix: "")
        default:
            return nil
        }
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        if let urls = fileURLs(on: info.draggingPasteboard), !urls.isEmpty {
            guard let location = uploadLocation(for: item) else { return false }
            onDropFiles?(urls, location)
            return true
        }

        if let location = copyDestination(for: info, over: item, childIndex: index), let currentAccount {
            let objects = drop.objects(in: info)
            guard ObjectDrag.canDrop(objects, at: location, in: currentAccount) else { return false }
            onDropObjects?(objects, location)
            return true
        }

        guard let drag = LocationDrag.read(from: info.draggingPasteboard) else { return false }

        if let id = drag.favoriteID {
            FavoritesStore.shared.perform(
                .move(id, to: index < 0 ? FavoritesStore.shared.favorites.count : index), undo: view.window?.undoManager
            )
            return true
        }

        let favorite = Favorite(account: drag.account, location: drag.location)
        return FavoritesStore.shared.perform(.add(favorite, at: index < 0 ? nil : index), undo: view.window?.undoManager)
    }

    private func fileURLs(on pasteboard: NSPasteboard) -> [URL]? {
        pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
    }

    // MARK: - Context menu

    /// Only the commands that apply to the row clicked. None at all for a heading or for
    /// empty space, and then no menu appears.
    private func menuItems(forRow row: Int) -> [NSMenuItem] {
        let commands: [(String, Selector)]
        switch outlineView.item(atRow: row) {
        case is SidebarFavoriteNode:
            commands = [(String(localized: "Rename"), #selector(renameClickedFavorite(_:))), (String(localized: "Remove from Sidebar"), #selector(removeClickedFavorite(_:)))]
        case let node as SidebarContainerNode:
            guard let place = place(for: node), !FavoritesStore.shared.contains(account: place.account, location: place.location) else { return [] }
            commands = [(String(localized: "Add to Sidebar"), #selector(addClickedContainer(_:)))]
        default:
            return []
        }
        return commands.map { title, action in
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
    }

    /// What the menu for a container or favorite offers, by name. For tests.
    func menuTitles(forPlace name: String) -> [String] {
        let row = (0..<outlineView.numberOfRows).first {
            switch outlineView.item(atRow: $0) {
            case let node as SidebarContainerNode: return node.container.name == name
            case let node as SidebarFavoriteNode: return node.favorite.displayName == name
            default: return false
            }
        }
        return row.map { menuItems(forRow: $0).map(\.title) } ?? []
    }

    private func place(for node: SidebarContainerNode) -> (account: ProviderAccount, location: BrowserLocation)? {
        currentAccount.map { ($0, BrowserLocation(container: node.container.name, prefix: "")) }
    }

    /// Saves the whole container as a favorite, as dragging it up there does.
    @objc private func addClickedContainer(_ sender: Any?) {
        guard let node = outlineView.item(atRow: outlineView.clickedRow) as? SidebarContainerNode, let place = place(for: node) else { return }
        FavoritesStore.shared.perform(.add(Favorite(account: place.account, location: place.location), at: nil), undo: view.window?.undoManager)
    }

    private func clickedFavorite() -> Favorite? {
        let row = outlineView.clickedRow
        guard row >= 0 else { return nil }
        return (outlineView.item(atRow: row) as? SidebarFavoriteNode)?.favorite
    }

    @objc private func renameClickedFavorite(_ sender: Any?) {
        guard outlineView.clickedRow >= 0 else { return }
        beginRenaming(row: outlineView.clickedRow)
    }

    @objc private func removeClickedFavorite(_ sender: Any?) {
        guard let favorite = clickedFavorite() else { return }
        FavoritesStore.shared.perform(.remove(favorite.id), undo: view.window?.undoManager)
    }

    // MARK: - Renaming

    private func beginRenamingSelectedFavorite() {
        let row = outlineView.selectedRow
        guard row >= 0, outlineView.item(atRow: row) is SidebarFavoriteNode else { return }
        beginRenaming(row: row)
    }

    private func beginRenaming(row: Int) {
        guard outlineView.item(atRow: row) is SidebarFavoriteNode else { return }
        outlineView.scrollRowToVisible(row)
        guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return }
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    // MARK: - Cells

    private func groupCell(text: String) -> NSTableCellView {
        let cell = makeCell(identifier: "group", hasImage: false)
        cell.textField?.font = .systemFont(ofSize: 11, weight: .semibold)
        cell.textField?.textColor = .secondaryLabelColor
        cell.textField?.stringValue = text
        cell.textField?.isEditable = false
        return cell
    }

    private func containerCell(text: String) -> NSTableCellView {
        let cell = makeCell(identifier: "container")
        cell.textField?.textColor = .labelColor
        cell.textField?.stringValue = text
        cell.textField?.isEditable = false
        cell.imageView?.isHidden = false
        cell.imageView?.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: containerNoun(currentAccount))
        cell.imageView?.contentTintColor = .secondaryLabelColor
        return cell
    }

    private func favoriteCell(for favorite: Favorite) -> NSTableCellView {
        let cell = makeCell(identifier: "favorite")
        cell.textField?.textColor = .labelColor
        cell.textField?.stringValue = favorite.displayName
        // Renameable in place, the way Finder's sidebar is.
        cell.textField?.isEditable = true
        cell.textField?.delegate = self
        cell.imageView?.isHidden = false
        // A whole container keeps the box icon it has in the list below; a folder
        // inside one gets the real Finder folder.
        if favorite.isContainerRoot {
            cell.imageView?.image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: containerNoun(favorite.account))
            cell.imageView?.contentTintColor = .secondaryLabelColor
        } else {
            cell.imageView?.image = BlobIcon.folder
            cell.imageView?.contentTintColor = nil
        }
        cell.toolTip = String(localized: "\(favorite.account.qualifiedName) \u{2014} \(favorite.location.path)")
        return cell
    }

    /// "Bucket" on S3, "Container" on Azure.
    private func containerNoun(_ account: ProviderAccount?) -> String {
        (account?.kind ?? .azureBlob) == .azureBlob ? String(localized: "Container") : String(localized: "Bucket")
    }

    private func makeCell(identifier: String, hasImage: Bool = true) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier(identifier)
        if let reused = outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            return reused
        }

        let textField = NSTextField(labelWithString: "")
        textField.lineBreakMode = .byTruncatingTail
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none

        let cell = SidebarCellView()
        cell.identifier = id
        cell.addSubview(textField)
        cell.textField = textField
        NSLayoutConstraint.activate([
            textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        guard hasImage else {
            // A heading lines up with the icons below it, not with their names.
            textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor).isActive = true
            return cell
        }

        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.setContentHuggingPriority(.required, for: .horizontal)
        imageView.imageScaling = .scaleProportionallyUpOrDown

        cell.addSubview(imageView)
        cell.imageView = imageView

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            cell.iconSize,
            imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor),
            textField.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 5),
        ])
        return cell
    }
}

// MARK: - NSMenuDelegate

extension ContainerSidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = menuItems(forRow: outlineView.clickedRow)
    }
}

/// A row that follows the sidebar icon size chosen in System Settings ▸ Appearance: the
/// outline view hands each cell the size in force, and changes it when the setting does.
private final class SidebarCellView: NSTableCellView {
    lazy var iconSize = (imageView ?? self).widthAnchor.constraint(equalToConstant: 16)

    override var rowSizeStyle: NSTableView.RowSizeStyle {
        didSet {
            // Headings keep their own small type at every size, as the system's do.
            guard imageView != nil else { return }
            let (font, icon): (CGFloat, CGFloat) = switch rowSizeStyle {
            case .small: (11, 14)
            case .large: (15, 20)
            default: (13, 16)
            }
            textField?.font = .systemFont(ofSize: font)
            iconSize.constant = icon
        }
    }
}

// MARK: - NSTextFieldDelegate (inline rename)

extension ContainerSidebarViewController: NSTextFieldDelegate {
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        let row = outlineView.row(for: field)
        guard row >= 0,
              let node = outlineView.item(atRow: row) as? SidebarFavoriteNode else { return }
        // Leaving the name as it was isn't giving it a custom one.
        guard field.stringValue != node.favorite.displayName else { return }
        FavoritesStore.shared.perform(.rename(node.favorite.id, to: field.stringValue), undo: view.window?.undoManager)
    }
}
