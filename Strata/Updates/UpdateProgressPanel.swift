import AppKit

/// "Checking for updates…" with a Cancel button, while Check for Updates… waits on GitHub.
/// A slow network can take ten seconds to answer or give up, and a menu command that shows
/// nothing for that long looks as if it did nothing.
@MainActor
final class UpdateProgressPanel {

    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 100), styleMask: [.titled], backing: .buffered, defer: true
    )
    private var onCancel: () -> Void = {}

    var isVisible: Bool { panel.isVisible }

    func show(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        panel.isReleasedWhenClosed = false
        panel.title = String(localized: "Software Update")

        let label = NSTextField(labelWithString: String(localized: "Checking for updates\u{2026}"))
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"

        let stack = NSStackView(views: [label, bar, cancel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        panel.contentView = content
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.widthAnchor.constraint(equalToConstant: 280),
            cancel.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
        ])
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func cancel(_ sender: Any?) {
        onCancel()
        close()
    }

    func close() { panel.close() }
}
