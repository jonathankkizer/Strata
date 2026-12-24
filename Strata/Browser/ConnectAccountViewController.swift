import AppKit

@MainActor
final class ConnectAccountViewController: NSViewController {

    /// Enumerates the accounts on offer for one provider. Async and throwing because
    /// both providers reach outside the app to answer — Azure to Resource Manager, S3
    /// to the AWS config on disk.
    typealias AccountLoader = @Sendable (ProviderKind) async throws -> ConnectableAccountList

    private let loader: AccountLoader
    private let onConnect: (ProviderAccount) -> Void
    private let onCancel: () -> Void

    /// Which provider's accounts are listed. Switching reloads the list.
    private var selectedKind: ProviderKind

    // MARK: - UI

    private let bodyContainer = NSView()

    // Loading state
    private let loadingStack = NSStackView()
    private let spinner = NSProgressIndicator()
    private let loadingLabel = NSTextField(labelWithString: "")
    /// Switches which provider's accounts are listed.
    private let providerControl = NSSegmentedControl()

    // List state
    private let listStack = NSStackView()
    private let searchField = NSSearchField()
    private let tableScrollView = NSScrollView()
    private let tableView = NSTableView()

    /// Says so when the list isn't all of them.
    private let incompleteLabel = NSTextField(labelWithString: "")

    // Fallback / error state
    private let fallbackStack = NSStackView()
    private let fallbackLabel = NSTextField(wrappingLabelWithString: "")
    /// Signs in, or leads to what's needed for it.
    private let fallbackIcon = NSImageView()
    private let tryAgainButton = NSButton(title: String(localized: "Try Again"), target: nil, action: nil)
    private let remedyButton = NSButton(title: "", target: nil, action: nil)
    private var remedy: Remedy?
    private enum Remedy { case signIn(SignIn), getCLI(ProviderKind) }
    /// Replaceable in tests.
    var performSignIn: (SignIn, String?) async throws -> Void = { try await $0.perform(code: $1) }

    // Manual entry — shown in all non-loading states
    private let manualField = NSTextField()
    /// Says why a typed name can't be connected to. Always laid out, so the sheet doesn't
    /// jump as it comes and goes.
    private let manualHint = NSTextField(labelWithString: " ")

    // Bottom buttons
    /// Leads to the form, for what no sign-in can list.
    private let addButton = NSButton(title: "", target: nil, action: nil)
    /// Signs in to Azure as somebody else as well, or to another directory.
    private let signInButton = NSButton(title: String(localized: "Sign In\u{2026}"), target: nil, action: nil)
    private(set) var form: AccountFormView?
    /// An account being given a new key, rather than one being added.
    private let editing: ProviderAccount?
    private let services: S3ServiceStore
    private let saved: SavedAccountStore
    /// Replaceable in tests.
    var checkEntry: (AccountEntry) async throws -> Void = { try await $0.check() }
    private var checking: Task<Void, Never>?
    private let checkingSpinner = NSProgressIndicator()
    private let profileNames: () -> [String]

    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let connectButton = NSButton(title: String(localized: "Connect"), target: nil, action: nil)

    // MARK: - Data

    private enum State { case loading, list, fallback(String), form }
    private var state: State = .loading

    /// Shared by every state, so the sheet doesn't resize when the accounts land, or
    /// don't.
    private static let listBodyHeight: CGFloat = 284

    private var allAccounts: [ConnectableAccount] = []
    private var filteredAccounts: [ConnectableAccount] = []

    private var hasStartedLoad = false
    /// Bumped per load so a slow answer for a provider the user has since switched away
    /// from is discarded rather than shown.
    private var loadToken = 0
    /// The single active height constraint on `bodyContainer`, swapped per state so
    /// they don't accumulate and conflict.
    private var bodyHeightConstraint: NSLayoutConstraint?

    // MARK: - Init

    init(loader: @escaping AccountLoader,
         initialKind: ProviderKind = .azureBlob,
         editing: ProviderAccount? = nil,
         services: S3ServiceStore = S3ServiceStore(),
         saved: SavedAccountStore = SavedAccountStore(),
         profileNames: @escaping () -> [String] = { AWSConfigFile.profilesOnDisk().map(\.name) },
         onConnect: @escaping (ProviderAccount) -> Void,
         onCancel: @escaping () -> Void) {
        self.loader = loader
        self.selectedKind = editing?.kind ?? initialKind
        self.editing = editing
        self.services = services
        self.saved = saved
        self.profileNames = profileNames
        self.onConnect = onConnect
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - View

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 420))

        // Title
        let titleLabel = NSTextField(labelWithString: editing.map { String(localized: "Update the Key for \u{201C}\($0.name)\u{201D}") } ?? String(localized: "Connect to Storage"))
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(labelWithString: editing == nil
            ? String(localized: "Choose an account you\u{2019}re signed in to, or add one with a key.")
            : String(localized: "The old one is replaced once the new one works."))
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        providerControl.segmentCount = Self.orderedKinds.count
        for (index, kind) in Self.orderedKinds.enumerated() {
            providerControl.setLabel(kind.displayName, forSegment: index)
        }
        providerControl.trackingMode = .selectOne
        providerControl.selectedSegment = Self.orderedKinds.firstIndex(of: selectedKind) ?? 0
        providerControl.isEnabled = editing == nil
        providerControl.target = self
        providerControl.action = #selector(providerChanged)
        providerControl.setAccessibilityLabel(String(localized: "Storage provider"))
        providerControl.translatesAutoresizingMaskIntoConstraints = false

        let headerSep = NSBox()
        headerSep.boxType = .separator
        headerSep.translatesAutoresizingMaskIntoConstraints = false

        // Body container (swaps loading / list / fallback)
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false

        // Manual entry field
        manualField.placeholderString = String(localized: "or enter an account name…")
        manualField.font = .systemFont(ofSize: 12)
        manualField.translatesAutoresizingMaskIntoConstraints = false
        manualField.target = self
        // Return only: a field with an action swallows the key, so the default button
        // never saw it.
        manualField.action = #selector(manualFieldSubmitted)
        manualField.setAccessibilityLabel(String(localized: "Account name"))
        (manualField.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        NotificationCenter.default.addObserver(self,
            selector: #selector(manualFieldChanged),
            name: NSControl.textDidChangeNotification,
            object: manualField)

        manualHint.font = .systemFont(ofSize: 11)
        manualHint.textColor = .secondaryLabelColor
        manualHint.translatesAutoresizingMaskIntoConstraints = false

        let footerSep = NSBox()
        footerSep.boxType = .separator
        footerSep.translatesAutoresizingMaskIntoConstraints = false

        // Buttons
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        if editing != nil { connectButton.title = String(localized: "Update") }
        connectButton.bezelStyle = .rounded
        connectButton.keyEquivalent = "\r"
        connectButton.target = self
        connectButton.action = #selector(connectClicked)
        connectButton.isEnabled = false
        connectButton.translatesAutoresizingMaskIntoConstraints = false

        let buttonRow = NSStackView(views: [cancelButton, connectButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(titleLabel)
        view.addSubview(subtitleLabel)
        view.addSubview(providerControl)
        view.addSubview(headerSep)
        view.addSubview(bodyContainer)
        view.addSubview(manualField)
        view.addSubview(manualHint)
        view.addSubview(footerSep)
        view.addSubview(buttonRow)

        addButton.target = self
        addButton.action = #selector(showForm(_:))
        signInButton.target = self
        signInButton.action = #selector(signIn(_:))
        checkingSpinner.style = .spinning
        checkingSpinner.controlSize = .small
        checkingSpinner.isDisplayedWhenStopped = false
        for button in [signInButton, addButton] { button.bezelStyle = .rounded }
        let leftRow = NSStackView(views: [signInButton, addButton, checkingSpinner])
        leftRow.spacing = 8
        leftRow.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(leftRow)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),

            providerControl.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 12),
            providerControl.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            providerControl.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),

            headerSep.topAnchor.constraint(equalTo: providerControl.bottomAnchor, constant: 14),
            headerSep.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerSep.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            bodyContainer.topAnchor.constraint(equalTo: headerSep.bottomAnchor),
            bodyContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bodyContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            manualField.topAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: 10),
            manualField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            manualField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            manualHint.topAnchor.constraint(equalTo: manualField.bottomAnchor, constant: 4),
            manualHint.leadingAnchor.constraint(equalTo: manualField.leadingAnchor),
            manualHint.trailingAnchor.constraint(lessThanOrEqualTo: manualField.trailingAnchor),

            footerSep.topAnchor.constraint(equalTo: manualHint.bottomAnchor, constant: 8),
            footerSep.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerSep.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            leftRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            leftRow.centerYAnchor.constraint(equalTo: buttonRow.centerYAnchor),

            buttonRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            buttonRow.topAnchor.constraint(equalTo: footerSep.bottomAnchor, constant: 12),
            buttonRow.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
        ])

        buildLoadingState()
        buildListState()
        buildFallbackState()

        applyState(.loading)
    }

    // MARK: - State builders

    private func buildLoadingState() {
        spinner.style = .spinning
        spinner.translatesAutoresizingMaskIntoConstraints = false
        // A spinning indicator renders at its frame size, and the regular 16pt
        // control is lost in a body this tall. 32pt is the size Apple uses for a
        // sheet-filling wait.
        NSLayoutConstraint.activate([
            spinner.widthAnchor.constraint(equalToConstant: 32),
            spinner.heightAnchor.constraint(equalToConstant: 32),
        ])

        loadingLabel.font = .systemFont(ofSize: 12)
        loadingLabel.textColor = .secondaryLabelColor
        loadingLabel.translatesAutoresizingMaskIntoConstraints = false

        loadingStack.orientation = .vertical
        loadingStack.alignment = .centerX
        loadingStack.spacing = 12
        loadingStack.translatesAutoresizingMaskIntoConstraints = false
        // Added to the *center* gravity area, not as plain arranged subviews:
        // `embed` pins the stack to all four edges of the body, and a vertical
        // stack packs arranged subviews into the leading (top) area — which left
        // the spinner clinging to the separator with the rest of the body empty
        // beneath it. Gravity areas are how AppKit centres along the main axis.
        loadingStack.addView(spinner, in: .center)
        loadingStack.addView(loadingLabel, in: .center)
    }

    private func buildListState() {
        searchField.placeholderString = String(localized: "Filter accounts…")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        (searchField.cell as? NSSearchFieldCell)?.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.delegate = self
        NotificationCenter.default.addObserver(self,
            selector: #selector(searchChanged),
            name: NSControl.textDidChangeNotification,
            object: searchField)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("account"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = 52
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)
        tableView.setAccessibilityLabel(String(localized: "Accounts"))
        let menu = NSMenu()
        menu.delegate = self
        tableView.menu = menu

        tableScrollView.documentView = tableView
        tableScrollView.hasVerticalScroller = true
        tableScrollView.drawsBackground = false
        tableScrollView.translatesAutoresizingMaskIntoConstraints = false

        listStack.orientation = .vertical
        listStack.spacing = 8
        listStack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 0, right: 20)
        listStack.translatesAutoresizingMaskIntoConstraints = false
        listStack.addArrangedSubview(searchField)
        listStack.addArrangedSubview(tableScrollView)

        incompleteLabel.font = .systemFont(ofSize: 11)
        incompleteLabel.textColor = .secondaryLabelColor
        incompleteLabel.lineBreakMode = .byTruncatingTail
        incompleteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        incompleteLabel.isHidden = true
        listStack.addArrangedSubview(incompleteLabel)

        // Gives up a line to the note above when there is one.
        let height = tableScrollView.heightAnchor.constraint(equalToConstant: 220)
        height.priority = .defaultHigh
        height.isActive = true
    }

    private func buildFallbackState() {
        fallbackLabel.font = .systemFont(ofSize: 12)
        fallbackLabel.textColor = .secondaryLabelColor
        fallbackLabel.alignment = .center
        fallbackLabel.translatesAutoresizingMaskIntoConstraints = false

        fallbackStack.orientation = .vertical
        fallbackStack.alignment = .centerX
        fallbackStack.spacing = 6
        fallbackStack.edgeInsets = NSEdgeInsets(top: 16, left: 40, bottom: 16, right: 40)
        fallbackStack.translatesAutoresizingMaskIntoConstraints = false
        fallbackIcon.symbolConfiguration = .init(pointSize: 34, weight: .light)
        fallbackIcon.contentTintColor = .tertiaryLabelColor
        // The centre, for the reason `buildLoadingState` gives.
        fallbackStack.addView(fallbackIcon, in: .center)
        fallbackStack.addView(fallbackLabel, in: .center)
        fallbackStack.setCustomSpacing(12, after: fallbackIcon)
        fallbackStack.setCustomSpacing(14, after: fallbackLabel)
        remedyButton.bezelStyle = .rounded
        remedyButton.target = self
        remedyButton.action = #selector(applyRemedy(_:))
        fallbackStack.addView(remedyButton, in: .center)

        // Some of these are fixed somewhere else first; this is trying again after, without switching providers back and forth to get it.
        tryAgainButton.target = self
        tryAgainButton.action = #selector(tryAgain(_:))
        tryAgainButton.bezelStyle = .rounded
        fallbackStack.addView(tryAgainButton, in: .center)
    }

    @objc private func tryAgain(_ sender: Any?) {
        reload()
    }

    // MARK: - State transitions

    private func applyState(_ newState: State) {
        state = newState
        addButton.isHidden = true
        signInButton.isHidden = true
        manualField.isHidden = false
        form = nil

        // Remove any current body child
        bodyContainer.subviews.forEach { $0.removeFromSuperview() }

        switch newState {
        case .loading:
            spinner.startAnimation(nil)
            manualField.isHidden = true
            // Deliberately the same height as the list: the sheet is already on
            // screen while this resolves, and the common path resizing itself the
            // moment the accounts arrive reads as a glitch.
            embed(loadingStack, in: bodyContainer, height: Self.listBodyHeight)

        case .list:
            spinner.stopAnimation(nil)
            // A name alone says nothing about where such a service is.
            manualField.isHidden = selectedKind == .s3Compatible
            signInButton.isHidden = selectedKind != .azureBlob
            showAddButton()
            embed(listStack, in: bodyContainer, height: Self.listBodyHeight)
            view.window?.makeFirstResponder(searchField)

        case .fallback(let message):
            spinner.stopAnimation(nil)
            fallbackLabel.stringValue = message
            remedyButton.isHidden = remedy == nil
            tryAgainButton.isHidden = false
            // A name can't be connected to without what's missing.
            manualField.isHidden = remedy != nil
            fallbackIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            switch remedy {
            case .signIn:
                remedyButton.title = String(localized: "Sign In\u{2026}")
                tryAgainButton.isHidden = true
                fallbackIcon.image = NSImage(systemSymbolName: "person.badge.key", accessibilityDescription: nil)
            case .getCLI(let kind):
                remedyButton.title = String(localized: "Get the \(kind == .azureBlob ? "Azure" : "AWS") CLI\u{2026}")
            case nil: break
            }
            showAddButton()
            embed(fallbackStack, in: bodyContainer, height: Self.listBodyHeight)
            view.window?.makeFirstResponder(remedy == nil ? manualField : remedyButton)

        case .form:
            spinner.stopAnimation(nil)
            manualField.isHidden = true
            let form = makeForm()
            form.translatesAutoresizingMaskIntoConstraints = false
            form.onChange = { [weak self] in self?.updateConnectEnabled() }
            self.form = form
            embed(form, in: bodyContainer, height: form.height)
            if let field = form.firstField { view.window?.makeFirstResponder(field) }
        }

        updateConnectEnabled()
    }

    private func makeForm() -> AccountFormView {
        switch selectedKind {
        case .azureBlob: AzureKeyFormView(store: saved, editing: editing)
        case .s3: S3KeyFormView(store: saved, profiles: Set(profileNames()), editing: editing)
        case .s3Compatible: S3ServiceFormView(store: services, profiles: profileNames(), editing: editing.flatMap { services.service(named: $0.name) })
        }
    }

    private func showAddButton() {
        addButton.title = switch selectedKind {
        case .azureBlob: String(localized: "Use a Key\u{2026}")
        case .s3: String(localized: "Use Access Keys\u{2026}")
        case .s3Compatible: String(localized: "Add Service\u{2026}")
        }
        addButton.isHidden = false
    }

    private func embed(_ child: NSView, in parent: NSView, height: CGFloat) {
        parent.addSubview(child)
        bodyHeightConstraint?.isActive = false
        let heightConstraint = parent.heightAnchor.constraint(equalToConstant: height)
        bodyHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            heightConstraint,
        ])
    }

    // MARK: - Loading

    /// The order the segmented control shows providers in.
    static let orderedKinds: [ProviderKind] = [.azureBlob, .s3, .s3Compatible]

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !hasStartedLoad else { return }
        hasStartedLoad = true
        if editing == nil { reload() } else { applyState(.form) }
    }

    @objc private func providerChanged() {
        let index = providerControl.selectedSegment
        guard index >= 0, index < Self.orderedKinds.count else { return }
        let kind = Self.orderedKinds[index]
        guard kind != selectedKind else { return }
        stopChecking()
        selectedKind = kind
        searchField.stringValue = ""
        manualField.stringValue = ""
        reload()
    }

    private func reload() {
        let kind = selectedKind
        loadingLabel.stringValue = Self.loadingMessage(for: kind)
        manualField.placeholderString = Self.manualEntryPlaceholder(for: kind)
        allAccounts = []
        filteredAccounts = []
        remedy = nil
        tableView.reloadData()
        applyState(.loading)
        loadToken += 1
        let token = loadToken

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let listing = try await self.loader(kind)
                let accounts = listing.accounts
                // The sheet may have been dismissed, or the user may have switched
                // provider while this was in flight — either way the answer is stale.
                guard self.view.window != nil, token == self.loadToken else { return }
                self.allAccounts = accounts
                self.filteredAccounts = accounts
                self.incompleteLabel.stringValue = listing.note ?? ""
                self.incompleteLabel.toolTip = listing.noteDetail
                self.incompleteLabel.isHidden = listing.note == nil
                if accounts.isEmpty {
                    self.applyState(kind == .s3Compatible ? .form : .fallback(Self.emptyMessage(for: kind)))
                } else {
                    self.applyState(.list)
                    self.tableView.reloadData()
                }
            } catch {
                guard self.view.window != nil, token == self.loadToken else { return }
                self.remedy = Self.remedy(for: error, kind: kind)
                self.applyState(.fallback(self.fallbackMessage(for: error, kind: kind)))
            }
        }
    }

    private static func loadingMessage(for kind: ProviderKind) -> String {
        switch kind {
        case .azureBlob: return String(localized: "Finding your storage accounts…")
        case .s3, .s3Compatible: return String(localized: "Reading your AWS profiles…")
        }
    }

    private static func manualEntryPlaceholder(for kind: ProviderKind) -> String {
        switch kind {
        case .azureBlob: return String(localized: "or enter an account name…")
        case .s3, .s3Compatible: return String(localized: "or enter a profile name…")
        }
    }

    private static func emptyMessage(for kind: ProviderKind) -> String {
        switch kind {
        case .azureBlob:
            return String(localized: "No storage accounts found under your Azure sign-in.")
        case .s3, .s3Compatible:
            return String(localized: "No AWS profiles found in ~/.aws. Run \u{201C}aws configure sso\u{201D} or \u{201C}aws configure\u{201D} in Terminal to make one.")
        }
    }

    private static func remedy(for error: Error, kind: ProviderKind) -> Remedy? {
        switch error {
        case AzureCLIError.binaryNotFound, AWSCLIError.binaryNotFound: .getCLI(kind)
        default: SignIn.offered(for: error, kind: kind, name: nil).map(Remedy.signIn)
        }
    }

    @objc private func applyRemedy(_ sender: Any?) {
        switch remedy {
        case .signIn(let signIn): begin(signIn)
        case .getCLI(let kind): NSWorkspace.shared.open(SignIn.installPage(for: kind))
        case nil: break
        }
    }

    private func begin(_ signIn: SignIn) {
        presentAsSheet(SignInViewController(signIn, perform: performSignIn, onSignedIn: { [weak self] in self?.reload() }))
    }

    /// Only offers manual entry when it could work. A missing or signed-out CLI
    /// breaks connecting by name exactly as it broke the list, so saying "you can
    /// still enter a name" there would just move the failure one step later.
    private func fallbackMessage(for error: Error, kind: ProviderKind) -> String {
        switch error {
        case AzureManagementError.managementForbidden:
            return String(localized: "Your sign-in can\u{2019}t list storage accounts, which needs Reader access to the subscription. You can still enter a name below.")
        case AzureManagementError.unauthorized, AzureCLIError.signInRequired:
            return String(localized: "Sign in to see your storage accounts.")
        case let error as AzureCLIError:
            return StorageErrorText.message(for: error, kind: kind).full
        case let error as AWSCLIError:
            return StorageErrorText.message(for: error, kind: kind).full
        default:
            return String(localized: "Couldn\u{2019}t list accounts. You can still enter a name below.\n\n\(StorageErrorText.summary(for: error, kind: kind))")
        }
    }

    // MARK: - Filtering

    @objc private func searchChanged() {
        // The table remembers a row number; what's highlighted, and so what Connect
        // opens, has to stay the same account as the rows around it come and go.
        let row = tableView.selectedRow
        let selected = filteredAccounts.indices.contains(row) ? filteredAccounts[row].name : nil
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            filteredAccounts = allAccounts
        } else {
            filteredAccounts = allAccounts.filter {
                $0.name.localizedCaseInsensitiveContains(query) ||
                $0.detail.localizedCaseInsensitiveContains(query)
            }
        }
        tableView.reloadData()
        if let selected, let index = filteredAccounts.firstIndex(where: { $0.name == selected }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        updateConnectEnabled()
    }

    // MARK: - Connect / Cancel

    /// Typing a name takes over from a highlighted row. Connect used to prefer the row,
    /// so typing "prodacct" and pressing Return connected to whatever was highlighted.
    @objc private func manualFieldChanged() {
        if !manualField.stringValue.isEmpty, tableView.selectedRow >= 0 {
            tableView.deselectAll(nil)
        }
        updateConnectEnabled()
    }

    @objc private func manualFieldSubmitted() {
        if connectButton.isEnabled { connectClicked() } else { NSSound.beep() }
    }

    private func updateConnectEnabled() {
        let typed = manualField.stringValue.trimmingCharacters(in: .whitespaces)
        manualHint.stringValue = typed.isEmpty || manualEntryName() != nil
            ? " " : String(localized: "Account names are 3\u{2013}24 lowercase letters and numbers.")
        switch state {
        case .loading:
            connectButton.isEnabled = false
        case .list, .fallback:
            let hasSelection = tableView.selectedRow >= 0
            connectButton.isEnabled = hasSelection || manualEntryName() != nil
        case .form:
            connectButton.isEnabled = checking == nil && form?.entry != nil
        }
    }

    private func resolvedAccountName() -> String? {
        if case .list = state, tableView.selectedRow >= 0 {
            return filteredAccounts[tableView.selectedRow].name
        }
        return manualEntryName()
    }

    /// The manually typed name, or nil when there isn't a usable one. An Azure name
    /// becomes the request hostname, so a string that can't be a storage account
    /// name is treated the same as no entry at all rather than handed to `connect`.
    private func manualEntryName() -> String? {
        let text = manualField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if selectedKind == .azureBlob, !AzureStorageEndpoint.isValidAccountName(text) {
            return nil
        }
        return text
    }

    @objc private func signIn(_ sender: Any?) { begin(.azure(AzureSignInHint())) }

    @objc private func showForm(_ sender: Any?) { applyState(.form) }

    /// Forgets a saved account and its key. What's stored in it isn't touched.
    @objc private func forget(_ sender: Any?) {
        let row = tableView.clickedRow
        guard filteredAccounts.indices.contains(row), let window = view.window else { return }
        let account = ProviderAccount(kind: selectedKind, name: filteredAccounts[row].name)
        SavedKeys.confirmForgetting(account, in: window, saved: saved, services: services) { [weak self] in self?.reload() }
    }

    @objc private func edit(_ sender: Any?) {
        let row = tableView.clickedRow
        guard filteredAccounts.indices.contains(row) else { return }
        let sheet = ConnectAccountViewController(
            loader: loader, editing: ProviderAccount(kind: selectedKind, name: filteredAccounts[row].name), services: services, saved: saved,
            profileNames: profileNames, onConnect: { [weak self] _ in self?.reload() }, onCancel: {}
        )
        presentAsSheet(sheet)
    }

    /// Finds out whether what's been typed works before keeping it, so that a mistyped key
    /// is put right here rather than turning up in the browser.
    private func connect(with entry: AccountEntry) {
        guard checking == nil, let form else { return }
        form.setEnabled(false)
        checkingSpinner.startAnimation(nil)
        checking = Task { [weak self, checkEntry] in
            var refusal: String?
            do {
                try await checkEntry(entry)
                guard !Task.isCancelled else { return }
                try entry.save()
            } catch {
                guard !Task.isCancelled else { return }
                refusal = Self.refusal(for: error, entry: entry)
            }
            guard let self else { return }
            self.stopChecking()
            if let refusal {
                form.setEnabled(true)
                form.refuse(refusal)
                self.updateConnectEnabled()
            } else {
                self.onConnect(entry.account)
                self.dismiss(nil)
            }
        }
        updateConnectEnabled()
    }

    private func stopChecking() {
        checking?.cancel()
        checking = nil
        checkingSpinner.stopAnimation(nil)
    }

    private static func refusal(for error: any Error, entry: AccountEntry) -> String {
        switch error {
        case SavedKeyError.notAllowed where entry.container == nil:
            entry.account.kind == .azureBlob
                ? String(localized: "This key can\u{2019}t list containers. If it\u{2019}s for one of them, enter which.")
                : String(localized: "These keys can\u{2019}t list buckets. If they\u{2019}re for one of them, enter which.")
        case SavedKeyError.refused:
            String(localized: "\(entry.account.kind.displayName) didn\u{2019}t accept that. Check it was copied whole.")
        default:
            StorageErrorText.message(for: error, kind: entry.account.kind).summary
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopChecking()
    }

    @objc private func connectClicked() {
        if case .form = state {
            if let entry = form?.entry { connect(with: entry) }
            return
        }
        guard let name = resolvedAccountName() else { return }
        if case .list = state, tableView.selectedRow >= 0, let directory = filteredAccounts[tableView.selectedRow].directory {
            AzureDirectoryStore().save(directory, for: name)
        }
        onConnect(ProviderAccount(kind: selectedKind, name: name))
        dismiss(nil)
    }

    @objc private func cancelClicked() {
        onCancel()
        dismiss(nil)
    }

    @objc private func rowDoubleClicked() {
        guard tableView.clickedRow >= 0, tableView.clickedRow < filteredAccounts.count else { return }
        tableView.selectRowIndexes(IndexSet(integer: tableView.clickedRow), byExtendingSelection: false)
        connectClicked()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - Filter field keys

extension ConnectAccountViewController: NSSearchFieldDelegate {

    /// Down Arrow goes to the list. Return connects to the highlighted account, or to the
    /// only one left.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === searchField, !filteredAccounts.isEmpty else { return false }
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            if tableView.selectedRow < 0 { tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
            return view.window?.makeFirstResponder(tableView) ?? false
        case #selector(NSResponder.insertNewline(_:)):
            if tableView.selectedRow < 0, filteredAccounts.count == 1 {
                tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
            guard tableView.selectedRow >= 0 else { return false }
            connectClicked()
            return true
        default:
            return false
        }
    }
}

// MARK: - Table data source / delegate

extension ConnectAccountViewController: NSTableViewDataSource, NSTableViewDelegate {

    func numberOfRows(in tableView: NSTableView) -> Int { filteredAccounts.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("AccountRow")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? AccountRowView) ?? {
            let v = AccountRowView()
            v.identifier = id
            return v
        }()
        cell.configure(with: filteredAccounts[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // And picking a row takes over from a typed name, so there's only ever one
        // candidate for Connect to act on.
        if tableView.selectedRow >= 0 { manualField.stringValue = "" }
        updateConnectEnabled()
    }
}

extension ConnectAccountViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard filteredAccounts.indices.contains(tableView.clickedRow), filteredAccounts[tableView.clickedRow].isSaved else { return }
        menu.addItem(withTitle: String(localized: "Edit\u{2026}"), action: #selector(edit(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Forget\u{2026}"), action: #selector(forget(_:)), keyEquivalent: "").target = self
    }
}

// MARK: - Row cell

@MainActor
private final class AccountRowView: NSTableCellView {

    private let nameLabel = NSTextField(labelWithString: "")
    private let secondaryLabel = NSTextField(labelWithString: "")
    private let badgeBox = NSView()
    private let badgeLabel = NSTextField(labelWithString: String(localized: "Data Lake"))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
        refreshBadgeColor()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshBadgeColor()
    }

    private func build() {
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        badgeLabel.font = .monospacedSystemFont(ofSize: 9, weight: .semibold)
        badgeLabel.textColor = .secondaryLabelColor
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeBox.wantsLayer = true
        badgeBox.layer?.cornerRadius = 4
        badgeBox.translatesAutoresizingMaskIntoConstraints = false
        badgeBox.addSubview(badgeLabel)
        badgeBox.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: badgeBox.topAnchor, constant: 1),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeBox.bottomAnchor, constant: -1),
            badgeLabel.leadingAnchor.constraint(equalTo: badgeBox.leadingAnchor, constant: 5),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeBox.trailingAnchor, constant: -5),
        ])

        let titleRow = NSStackView(views: [nameLabel, badgeBox])
        titleRow.orientation = .horizontal
        titleRow.spacing = 6
        titleRow.alignment = .centerY

        secondaryLabel.font = .systemFont(ofSize: 11)
        secondaryLabel.textColor = .secondaryLabelColor
        secondaryLabel.lineBreakMode = .byTruncatingTail
        secondaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [titleRow, secondaryLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(with account: ConnectableAccount) {
        nameLabel.stringValue = account.name
        secondaryLabel.stringValue = account.detail
        badgeLabel.stringValue = account.badge ?? ""
        badgeBox.isHidden = account.badge == nil
    }

    private func refreshBadgeColor() {
        // `cgColor` resolves against whatever is being drawn now, not this view.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            badgeBox.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }
    }
}
