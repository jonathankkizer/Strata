import AppKit

/// An account somebody has finished describing: how to find out whether it works, and how
/// to keep it if it does.
struct AccountEntry {
    var account: ProviderAccount
    /// Nil when there's nothing new to try: the keys are in a profile, which the AWS CLI
    /// answers for.
    var trial: (any StorageProvider)?
    var container: String?
    var save: () throws -> Void

    /// Asks the service for something the key ought to be able to do.
    func check() async throws {
        guard let trial else { return }
        guard let container else { return _ = try await trial.listContainers() }
        // The first page says enough, and there could be thousands: in a task of its own, to
        // be stopped once that's in.
        let listing = Task {
            try await trial.listObjects(in: StorageContainer(name: container), prefix: "") { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await withTaskCancellationHandler { try await listing.value } onCancel: { listing.cancel() }
        } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {}
        try Task.checkCancellation()
    }
}

/// The fields for an account that has to be typed in, for the Connect sheet: rows of labels
/// and fields, and a line underneath that says what's wanted or what's wrong.
@MainActor
class AccountFormView: NSView, NSTextFieldDelegate {

    private let grid = NSGridView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    var onChange: () -> Void = {}
    /// Why the service turned the last attempt away, until something's changed.
    private var refusal: String?

    init(rows: [(label: String, field: NSView)]) {
        super.init(frame: .zero)
        for row in rows {
            let label = NSTextField(labelWithString: row.label)
            grid.addRow(with: [label, row.field])
            if let field = row.field as? NSTextField {
                field.delegate = self
                field.lineBreakMode = .byTruncatingTail
                field.cell?.isScrollable = true
            }
            row.field.setContentHuggingPriority(.init(1), for: .horizontal)
            row.field.setAccessibilityLabel(row.label.trimmingCharacters(in: CharacterSet(charactersIn: ":")))
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 8
        hint.font = .systemFont(ofSize: 11)
        hint.preferredMaxLayoutWidth = 440
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [grid, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            hint.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - For each form

    /// What's been typed, once it's enough to connect with.
    var entry: AccountEntry? { nil }
    /// What's wrong, once there's something to be wrong; until then, what's wanted.
    var advice: String { "" }
    /// Where the keyboard starts.
    var firstField: NSView? { nil }
    /// Called before anything else learns that a field changed.
    func changed(_ field: NSTextField?) {}

    // MARK: -

    var hintText: String { refusal ?? advice }

    /// Room for the fields and three lines underneath.
    var height: CGFloat { max(284, grid.fittingSize.height + 24 + 16 + 50) }

    func setRow(of field: NSView, hidden: Bool) { grid.cell(for: field)?.row?.isHidden = hidden }

    func refuse(_ reason: String) {
        refusal = reason
        showHint()
    }

    func setEnabled(_ enabled: Bool) {
        for row in 0..<grid.numberOfRows { (grid.cell(atColumnIndex: 1, rowIndex: row).contentView as? NSControl)?.isEnabled = enabled }
    }

    func refresh() {
        refusal = nil
        showHint()
        onChange()
    }

    func showHint() {
        hint.stringValue = hintText
        hint.textColor = refusal == nil ? .secondaryLabelColor : .systemRed
    }

    func controlTextDidChange(_ notification: Notification) {
        changed(notification.object as? NSTextField)
        refresh()
    }

    /// Shows what can't be changed as plain text rather than as a field that won't take any.
    static func fix(_ field: NSTextField) {
        field.isEditable = false
        field.isSelectable = true
        field.isBezeled = false
        field.drawsBackground = false
    }

    static func text(_ field: NSTextField) -> String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    static func optional(_ field: NSTextField) -> String? { text(field).isEmpty ? nil : text(field) }
}

// MARK: - Azure

/// An Azure account by its key or a shared access signature. One field takes either, or a
/// connection string, or a signed address, and fills in the rest from it.
final class AzureKeyFormView: AccountFormView {
    let nameField = NSTextField()
    let keyField = NSSecureTextField()
    let containerField = NSTextField()
    private let store: SavedAccountStore
    private let editing: ProviderAccount?
    private var pasted: Result<AzureKeyText, AzureKeyText.Problem>?

    init(store: SavedAccountStore, editing: ProviderAccount? = nil) {
        self.store = store
        self.editing = editing
        super.init(rows: [
            (String(localized: "Account name:"), nameField),
            (String(localized: "Key or SAS:"), keyField),
            (String(localized: "Container:"), containerField),
        ])
        nameField.placeholderString = "mystorageaccount"
        keyField.placeholderString = String(localized: "Paste a key, SAS or connection string")
        containerField.placeholderString = String(localized: "All of them")
        if let editing {
            nameField.stringValue = editing.name
            Self.fix(nameField)
            containerField.stringValue = store[editing]?.container ?? ""
        }
        showHint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var firstField: NSView? { editing == nil ? nameField : keyField }

    override func changed(_ field: NSTextField?) {
        guard field === keyField else { return }
        let text = Self.text(keyField)
        guard !text.isEmpty else { return pasted = nil }
        do {
            let found = try AzureKeyText(text)
            pasted = .success(found)
            if editing == nil, let account = found.account { nameField.stringValue = account }
            if let container = found.container { containerField.stringValue = container }
        } catch { pasted = .failure(error) }
    }

    private var isWrongAccount: Bool {
        guard case .success(let found)? = pasted, let account = found.account else { return false }
        return account != Self.text(nameField)
    }

    override var entry: AccountEntry? {
        let name = Self.text(nameField), container = Self.optional(containerField)
        guard AzureStorageEndpoint.isValidAccountName(name), case .success(let found)? = pasted, !isWrongAccount,
              !found.isForOneContainer || container != nil else { return nil }
        let account = ProviderAccount.azure(name), store = store
        let method: SavedAccount.Method = if case .azureKey = found.secret { .accountKey } else { .sharedAccessSignature }
        return AccountEntry(
            account: account,
            trial: AzureBlobProvider(endpoint: AzureStorageEndpoint(account: name), secret: SavedSecret(account: account, trying: found.secret), container: container),
            container: container
        ) {
            try store.save(SavedAccount(account: account, method: method, container: container, expires: found.expires), secret: found.secret)
        }
    }

    override var advice: String {
        switch pasted {
        case .failure(.unrecognised):
            return String(localized: "That isn\u{2019}t a storage key, a SAS or a connection string. Copy one whole from the storage account\u{2019}s page in the Azure portal.")
        case .failure(.otherCloud):
            return String(localized: "That\u{2019}s for an account outside the public Azure cloud, which Strata can\u{2019}t connect to yet.")
        case .failure(.singleBlob):
            return String(localized: "That SAS is for a single blob. Strata needs one for a container or the whole account.")
        case .success(let found):
            if isWrongAccount { return String(localized: "That\u{2019}s for a different account, \u{201C}\(found.account ?? "")\u{201D}.") }
            if let expires = found.expires, expires < Date() { return String(localized: "That SAS has run out.") }
            if found.isForOneContainer, Self.optional(containerField) == nil { return String(localized: "That SAS is for one container. Enter which.") }
        case nil: break
        }
        let name = Self.text(nameField)
        if !name.isEmpty, !AzureStorageEndpoint.isValidAccountName(name) {
            return String(localized: "Account names are 3\u{2013}24 lowercase letters and numbers.")
        }
        return String(localized: "Find these in the Azure portal, on the storage account\u{2019}s page, under Security + networking. The key is kept in your Keychain.")
    }
}

// MARK: - S3

/// Access keys for Amazon S3.
final class S3KeyFormView: AccountFormView {
    let nameField = NSTextField()
    let idField = NSTextField()
    let secretField = NSSecureTextField()
    let regionField = NSTextField()
    let bucketField = NSTextField()
    private let store: SavedAccountStore
    private let profiles: Set<String>
    private let editing: ProviderAccount?

    init(store: SavedAccountStore, profiles: Set<String>, editing: ProviderAccount? = nil) {
        self.store = store
        self.profiles = profiles
        self.editing = editing
        super.init(rows: [
            (String(localized: "Name:"), nameField),
            (String(localized: "Access key ID:"), idField),
            (String(localized: "Secret access key:"), secretField),
            (String(localized: "Region:"), regionField),
            (String(localized: "Bucket:"), bucketField),
        ])
        nameField.placeholderString = String(localized: "What to call it")
        idField.placeholderString = "AKIA\u{2026}"
        regionField.placeholderString = "us-east-1"
        bucketField.placeholderString = String(localized: "All of them")
        if let editing {
            nameField.stringValue = editing.name
            Self.fix(nameField)
            regionField.stringValue = store[editing]?.region ?? ""
            bucketField.stringValue = store[editing]?.container ?? ""
        }
        showHint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var firstField: NSView? { editing == nil ? nameField : idField }

    override var entry: AccountEntry? {
        guard problem == nil, let name = Self.optional(nameField), let id = Self.optional(idField), let secret = Self.optional(secretField) else { return nil }
        let account = ProviderAccount.s3(profile: name), keys = AccountSecret.awsKeys(id: id, secret: secret), store = store
        let region = Self.optional(regionField) ?? "us-east-1", bucket = Self.optional(bucketField)
        return AccountEntry(
            account: account,
            trial: S3Provider(
                profile: name, region: region, onlyBucket: bucket,
                credentialSource: SavedAWSKeys(secret: SavedSecret(account: account, trying: keys))
            ),
            container: bucket
        ) {
            try store.save(SavedAccount(account: account, method: .accessKeys, region: region, container: bucket), secret: keys)
        }
    }

    private var problem: String? {
        let name = Self.text(nameField)
        if editing == nil, profiles.contains(name) { return String(localized: "There\u{2019}s already an AWS profile called \u{201C}\(name)\u{201D}. Choose another name.") }
        if Self.text(idField).hasPrefix("ASIA") {
            return String(localized: "Keys that start with ASIA are temporary and won\u{2019}t work for long. Sign in with a profile instead.")
        }
        if let region = Self.optional(regionField), !S3Endpoint.isValidRegion(region) { return String(localized: "Regions are lowercase letters, numbers and hyphens.") }
        return nil
    }

    override var advice: String {
        if let problem { return problem }
        if editing == nil, store[.s3(profile: Self.text(nameField))] != nil { return String(localized: "This replaces the keys already saved under that name.") }
        return String(localized: "Fill in Bucket if the keys are only for one. They\u{2019}re kept in your Keychain. If your company uses single sign-on, sign in with a profile instead.")
    }
}

/// Where an S3-compatible service is, and its keys or the AWS profile that has them.
final class S3ServiceFormView: AccountFormView {
    let nameField = NSTextField()
    let endpointField = NSTextField()
    let sourcePopUp = NSPopUpButton()
    let idField = NSTextField()
    let secretField = NSSecureTextField()
    let regionField = NSTextField()
    let bucketField = NSTextField()
    private let store: S3ServiceStore
    private let editing: S3Service?

    init(store: S3ServiceStore, profiles: [String], editing: S3Service? = nil) {
        self.store = store
        self.editing = editing
        super.init(rows: [
            (String(localized: "Name:"), nameField),
            (String(localized: "Endpoint:"), endpointField),
            (String(localized: "Keys:"), sourcePopUp),
            (String(localized: "Access key ID:"), idField),
            (String(localized: "Secret access key:"), secretField),
            (String(localized: "Region:"), regionField),
            (String(localized: "Bucket:"), bucketField),
        ])
        nameField.placeholderString = "NAS"
        endpointField.placeholderString = String(localized: "https://s3.example.com or localhost:9000")
        regionField.placeholderString = "us-east-1"
        bucketField.placeholderString = String(localized: "All of them")
        sourcePopUp.addItem(withTitle: String(localized: "Keep in my Keychain"))
        if !profiles.isEmpty {
            sourcePopUp.menu?.addItem(.separator())
            sourcePopUp.menu?.addItem(.sectionHeader(title: String(localized: "Use an AWS Profile")))
            for profile in profiles {
                // Added to the menu itself: the pop-up drops an item with the title of
                // one it has.
                let item = NSMenuItem(title: profile, action: nil, keyEquivalent: "")
                item.representedObject = profile
                sourcePopUp.menu?.addItem(item)
            }
        }
        sourcePopUp.target = self
        sourcePopUp.action = #selector(sourceChanged(_:))
        if let editing {
            nameField.stringValue = editing.name
            Self.fix(nameField)
            endpointField.stringValue = editing.endpoint.absoluteString
            regionField.stringValue = editing.region
            bucketField.stringValue = editing.bucket ?? ""
            if let item = sourcePopUp.itemArray.first(where: { $0.representedObject as? String == editing.profile && editing.profile != nil }) { sourcePopUp.select(item) }
        }
        showKeyRows()
        showHint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var firstField: NSView? { editing == nil ? nameField : idField }

    private var profile: String? { sourcePopUp.selectedItem?.representedObject as? String }

    @objc func sourceChanged(_ sender: Any?) {
        showKeyRows()
        refresh()
    }

    private func showKeyRows() {
        for field in [idField, secretField] { setRow(of: field, hidden: profile != nil) }
    }

    /// The service as typed, whether or not there are keys for it yet.
    var service: S3Service? {
        guard let name = Self.optional(nameField), let endpoint = try? S3Service.endpoint(from: endpointField.stringValue) else { return nil }
        let region = Self.optional(regionField) ?? "us-east-1"
        guard S3Endpoint.isValidRegion(region) else { return nil }
        return S3Service(name: name, endpoint: endpoint, profile: profile, region: region, bucket: Self.optional(bucketField))
    }

    override var entry: AccountEntry? {
        guard let service else { return nil }
        let account = ProviderAccount(kind: .s3Compatible, name: service.name), store = store
        if service.profile != nil {
            return AccountEntry(account: account, container: service.bucket) {
                // Keys from before it used a profile have no more use.
                try store.secrets.remove(for: account)
                store.save(service)
            }
        }
        guard let id = Self.optional(idField), let secret = Self.optional(secretField) else { return nil }
        let keys = AccountSecret.awsKeys(id: id, secret: secret)
        return AccountEntry(
            account: account,
            trial: S3Provider(
                profile: service.name, region: service.region, customHost: service.endpoint, serviceName: service.name, onlyBucket: service.bucket,
                credentialSource: SavedAWSKeys(secret: SavedSecret(account: account, trying: keys))
            ),
            container: service.bucket
        ) {
            try store.secrets.save(keys, for: account)
            store.save(service)
        }
    }

    override var advice: String {
        if let address = Self.optional(endpointField) {
            do {
                _ = try S3Service.endpoint(from: address)
            } catch .insecure {
                return String(localized: "Use https for a service that isn\u{2019}t on this network. Over http, anyone on the way could read your files.")
            } catch {
                return String(localized: "That isn\u{2019}t an address Strata can use. Enter only where the service is, without a bucket.")
            }
        }
        if let region = Self.optional(regionField), !S3Endpoint.isValidRegion(region) {
            return String(localized: "Regions are lowercase letters, numbers and hyphens.")
        }
        if editing == nil, store.service(named: Self.text(nameField)) != nil {
            return String(localized: "This replaces the service already saved under that name.")
        }
        return String(localized: "For MinIO, Cloudflare R2, Backblaze B2, a NAS and anything else that speaks S3. Fill in Bucket if the keys are only for one.")
    }
}
