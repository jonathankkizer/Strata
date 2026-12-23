import AppKit

/// One browsing surface and everything that goes with where it is: the account it's
/// connected to, that account's containers, and its own Back and Forward. A window has one,
/// or two side by side, and each can be in a different account.
@MainActor
final class BrowserPane {
    let content = BrowserContentViewController()

    var provider: (any StorageProvider)?
    var account: ProviderAccount?
    var containers: [StorageContainer] = []
    var containerName: String?

    var history = BrowserHistory()
    /// Set while Back/Forward is driving the location, so the resulting change isn't
    /// recorded as a new visit and doesn't truncate the forward stack.
    var isNavigatingHistory = false
    /// A location to land on once the account's containers have loaded.
    var pendingRestoreLocation: BrowserLocation?

    /// Counts connections, so an account that answers after the pane has moved on to
    /// another can't fill it with its own containers.
    var connectToken = 0
    var connectTask: Task<Void, Never>?

    /// Transfers whose ending this pane has already taken into account. Whatever finished
    /// before it opened is already in what it will list.
    var seenCompletions = Set(TransferQueue.shared.transfers.filter { $0.state == .completed }.map(\.id))
    /// Keys written or removed since the listing was last brought up to date.
    var changedKeys: [String] = []
    /// What to select once the listing has caught up: something just renamed.
    var keyToReveal: String?
    var refreshTask: Task<Void, Never>?

    /// Stop listing and connecting for it. Transfers belong to the queue and carry on.
    func cancelPendingWork() {
        connectToken += 1
        connectTask?.cancel()
        refreshTask?.cancel()
        content.cancelLoading()
    }

    func saved() -> BrowserSession.Pane? {
        account.map {
            BrowserSession.Pane(account: $0, container: content.location?.container, prefix: content.location?.prefix ?? "", mode: content.mode.rawValue)
        }
    }
}

/// Holds one pane, or two with a divider between them.
///
/// A plain split view rather than a second `NSSplitViewController`, which would answer
/// Hide Sidebar and Hide Inspector before the window's own could.
@MainActor
final class PanesViewController: NSViewController, NSSplitViewDelegate {
    static let minimumPaneWidth: CGFloat = 280
    private let split = NSSplitView()
    private var needsEqualWidths = false

    override func loadView() {
        split.isVertical = true
        split.dividerStyle = .thin
        split.delegate = self
        view = split
    }

    func show(_ contents: [BrowserContentViewController]) {
        for child in children where !contents.contains(where: { $0 === child }) {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        for content in contents where content.parent == nil {
            addChild(content)
            split.addArrangedSubview(content.view)
            needsEqualWidths = contents.count > 1
        }
        split.adjustSubviews()
        view.needsLayout = true
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard needsEqualWidths, split.bounds.width > 0 else { return }
        needsEqualWidths = false
        split.setPosition(((split.bounds.width - split.dividerThickness) / 2).rounded(), ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        children.forEach { ($0 as? BrowserContentViewController)?.list.fitColumns() }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        proposed + Self.minimumPaneWidth
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        proposed - Self.minimumPaneWidth
    }
}

/// A pane's root view. Clicks nothing else wanted (a message, the space around it) come
/// here, and count as clicking on the pane.
final class PaneView: NSView {
    var onClick: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    /// Somewhere for the keyboard to rest when there are no rows, but not a stop for Tab.
    override var canBecomeKeyView: Bool { false }

    override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }
}
