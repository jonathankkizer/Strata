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

    /// What would let this pane connect, if signing in is all that stopped it.
    var neededSignIn: SignIn?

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
        // Some size until the window gives it one; a pane can't be laid out in none.
        split.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view = split
    }

    func show(_ contents: [BrowserContentViewController]) {
        for child in children where !contents.contains(where: { $0 === child }) {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        for content in contents where content.parent == nil {
            addChild(content)
            // In its half from the start: laid out with no width first, its contents can't
            // all fit and break their constraints.
            if contents.count > 1, split.bounds.width > 0 {
                let half = NSSize(width: ((split.bounds.width - split.dividerThickness) / 2).rounded(), height: split.bounds.height)
                split.arrangedSubviews.first?.setFrameSize(half)
                content.view.frame = NSRect(origin: NSPoint(x: half.width + split.dividerThickness, y: 0), size: half)
            }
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
        for case let content as BrowserContentViewController in children {
            content.view.layoutSubtreeIfNeeded()
            content.fitWidth()
        }
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        proposed + Self.minimumPaneWidth
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        proposed - Self.minimumPaneWidth
    }
}

/// Across the top of each pane when there are two: its close button, and its account.
final class PaneHeaderView: NSBox {
    var onClose: (() -> Void)?
    var name = "" { didSet { label.stringValue = name } }
    var isActive = false {
        didSet {
            fillColor = isActive ? .controlAccentColor.withAlphaComponent(0.18) : .clear
            label.textColor = isActive ? .labelColor : .secondaryLabelColor
        }
    }

    let closeButton = NSButton()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        boxType = .custom
        borderWidth = 0
        cornerRadius = 0
        contentViewMargins = .zero
        fillColor = .clear

        let closeName = String(localized: "Close Pane")
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: closeName)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.toolTip = closeName
        closeButton.setAccessibilityLabel(closeName)
        closeButton.target = self
        closeButton.action = #selector(close)

        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let line = NSBox()
        line.boxType = .separator
        for view in [closeButton, label, line] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // Panes start with no width, so what's across them can't insist on any.
        let labelEnd = label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -28)
        labelEnd.priority = .defaultHigh
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelEnd,
            line.leadingAnchor.constraint(equalTo: leadingAnchor),
            line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func close() { onClose?() }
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
