import AppKit

/// Sees somebody through a sign-in: waits while they do it in the browser, or takes the
/// code a role asks for.
///
/// Dismissing it stops the CLI, which would otherwise go on waiting for the browser.
@MainActor
final class SignInViewController: NSViewController {

    enum Step: Equatable { case waiting, code, checking, failed(String), missingTool }

    private let signIn: SignIn
    private let perform: (SignIn, String?) async throws -> Void
    private let onSignedIn: () -> Void
    private(set) var step: Step = .waiting
    private var work: Task<Void, Never>?

    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    let codeField = NSTextField()
    private let spinner = NSProgressIndicator()
    let actionButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)

    init(
        _ signIn: SignIn,
        perform: @escaping (SignIn, String?) async throws -> Void = { try await $0.perform(code: $1) },
        onSignedIn: @escaping () -> Void = {}
    ) {
        self.signIn = signIn
        self.perform = perform
        self.onSignedIn = onSignedIn
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        icon.image = NSImage(systemSymbolName: signIn.needsCode ? "lock.shield" : "person.badge.key", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .regular)
        icon.contentTintColor = .controlAccentColor
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.preferredMaxLayoutWidth = 300
        detailLabel.isSelectable = true
        codeField.placeholderString = "123456"
        codeField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        codeField.contentType = .oneTimeCode
        codeField.setAccessibilityLabel(String(localized: "Authenticator code"))
        codeField.delegate = self
        codeField.widthAnchor.constraint(equalToConstant: 110).isActive = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        actionButton.bezelStyle = .rounded
        actionButton.keyEquivalent = "\r"
        actionButton.target = self
        actionButton.action = #selector(act(_:))

        let text = NSStackView(views: [titleLabel, detailLabel, codeField])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 6
        text.setCustomSpacing(10, after: detailLabel)
        let buttons = NSStackView(views: [spinner, NSView(), cancelButton, actionButton])
        buttons.spacing = 8

        let root = NSView()
        for view in [icon, text, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 400),
            icon.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            icon.widthAnchor.constraint(equalToConstant: 40),
            text.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            text.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(equalTo: text.bottomAnchor, constant: 18),
            buttons.leadingAnchor.constraint(equalTo: text.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
        ])
        view = root
        show(signIn.needsCode ? .code : .waiting)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if signIn.needsCode { view.window?.makeFirstResponder(codeField) } else if work == nil { start() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        work?.cancel()
    }

    private func start(code: String? = nil) {
        show(code == nil ? .waiting : .checking)
        work?.cancel()
        work = Task { [weak self, signIn, perform] in
            do {
                try await perform(signIn, code)
                guard !Task.isCancelled, let self else { return }
                self.finish()
            } catch {
                guard !Task.isCancelled, let self else { return }
                switch error {
                case AzureCLIError.binaryNotFound, AWSCLIError.binaryNotFound: self.show(.missingTool)
                default: self.show(.failed(StorageErrorText.message(for: error, kind: signIn.kind).summary))
                }
            }
        }
    }

    private func finish() {
        // They're in the browser, looking at a page that says to close it.
        if !NSApp.isActive, !UpdateCoordinator.isRunningTests {
            NSApp.activate()
            NSApp.requestUserAttention(.informationalRequest)
        }
        dismiss(nil)
        NotificationCenter.default.post(name: .didSignIn, object: signIn.kind)
        onSignedIn()
    }

    private func show(_ step: Step) {
        self.step = step
        let service = signIn.kind == .azureBlob ? "Azure" : "AWS"
        codeField.isHidden = !signIn.needsCode || step == .missingTool
        codeField.isEnabled = step != .checking
        actionButton.isHidden = false
        spinner.stopAnimation(nil)
        switch step {
        case .waiting:
            titleLabel.stringValue = String(localized: "Signing in to \(service)\u{2026}")
            detailLabel.stringValue = String(localized: "Finish in your browser. Strata carries on by itself when you\u{2019}re done.")
            actionButton.isHidden = true
            spinner.startAnimation(nil)
        case .checking:
            actionButton.isEnabled = false
            spinner.startAnimation(nil)
        case .code:
            if case .awsCode(let profile, let device) = signIn {
                titleLabel.stringValue = String(localized: "Enter the code from your authenticator")
                detailLabel.stringValue = String(localized: "The \u{201C}\(profile)\u{201D} profile asks for one from \(device).")
            }
            actionButton.title = String(localized: "Sign In")
            codeChanged()
        case .failed(let reason):
            titleLabel.stringValue = String(localized: "You weren\u{2019}t signed in to \(service).")
            detailLabel.stringValue = reason
            actionButton.title = signIn.needsCode ? String(localized: "Sign In") : String(localized: "Try Again")
            actionButton.isEnabled = true
            if signIn.needsCode {
                codeField.stringValue = ""
                codeChanged()
                view.window?.makeFirstResponder(codeField)
            }
        case .missingTool:
            titleLabel.stringValue = String(localized: "Strata needs the \(service) CLI to sign you in.")
            detailLabel.stringValue = String(localized: "It\u{2019}s a free download. If you already have it, set its location in Settings \u{25B8} Accounts.")
            actionButton.title = String(localized: "Get the \(service) CLI\u{2026}")
            actionButton.isEnabled = true
        }
    }

    private func codeChanged() {
        actionButton.isEnabled = codeField.stringValue.contains(/^\s*\d{6}\s*$/)
    }

    @objc private func act(_ sender: Any?) {
        switch step {
        case .missingTool:
            NSWorkspace.shared.open(SignIn.installPage(for: signIn.kind))
            dismiss(nil)
        case .waiting, .checking:
            break
        case .code, .failed:
            start(code: signIn.needsCode ? codeField.stringValue.trimmingCharacters(in: .whitespaces) : nil)
        }
    }

    @objc private func cancel(_ sender: Any?) { dismiss(nil) }
}

extension SignInViewController: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) { codeChanged() }
}
