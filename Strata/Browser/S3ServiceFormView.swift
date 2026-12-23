import AppKit

/// Where an S3-compatible service is and which profile's keys it takes, for the Connect
/// sheet.
@MainActor
final class S3ServiceFormView: NSView, NSTextFieldDelegate {

    let nameField = NSTextField()
    let endpointField = NSTextField()
    let regionField = NSTextField()
    let profilePopUp = NSPopUpButton()
    private let hint = NSTextField(wrappingLabelWithString: "")
    /// Names already saved, which this would replace.
    private let taken: Set<String>
    var onChange: () -> Void = {}

    init(profiles: [String], taken: Set<String>) {
        self.taken = taken
        super.init(frame: .zero)
        nameField.placeholderString = "NAS"
        endpointField.placeholderString = String(localized: "https://s3.example.com or localhost:9000")
        regionField.placeholderString = "us-east-1"
        profilePopUp.addItems(withTitles: profiles)
        for field in [nameField, endpointField, regionField] {
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
        }
        nameField.setAccessibilityLabel(String(localized: "Name"))
        endpointField.setAccessibilityLabel(String(localized: "Endpoint"))
        regionField.setAccessibilityLabel(String(localized: "Region"))
        profilePopUp.setAccessibilityLabel(String(localized: "AWS profile"))

        func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }
        let grid = NSGridView(views: [
            [label(String(localized: "Name:")), nameField],
            [label(String(localized: "Endpoint:")), endpointField],
            [label(String(localized: "Profile:")), profilePopUp],
            [label(String(localized: "Region:")), regionField],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        grid.columnSpacing = 8

        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [grid, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            grid.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 16),
            hint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            hint.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -32),
        ])
        refreshHint()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// What's been typed, once it's enough to connect with.
    var service: S3Service? {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let region = regionField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let profile = profilePopUp.titleOfSelectedItem,
              region.isEmpty || S3Endpoint.isValidRegion(region),
              let endpoint = try? S3Service.endpoint(from: endpointField.stringValue) else { return nil }
        return S3Service(name: name, endpoint: endpoint, profile: profile, region: region.isEmpty ? "us-east-1" : region)
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshHint()
        onChange()
    }

    private func refreshHint() { hint.stringValue = hintText }

    /// What's wrong, once there's something to be wrong; until then, what's wanted.
    var hintText: String {
        if profilePopUp.numberOfItems == 0 {
            return String(localized: "The service\u{2019}s keys go in an AWS profile, and there aren\u{2019}t any yet. Run \u{201C}aws configure --profile \u{2026}\u{201D} in Terminal, enter the keys, then come back.")
        }
        let address = endpointField.stringValue.trimmingCharacters(in: .whitespaces)
        if !address.isEmpty {
            do {
                _ = try S3Service.endpoint(from: address)
            } catch .insecure {
                return String(localized: "Use https for a service that isn\u{2019}t on this network. Over http, anyone on the way could read your files.")
            } catch {
                return String(localized: "That isn\u{2019}t an address Strata can use. Enter only where the service is, without a bucket.")
            }
        }
        let region = regionField.stringValue.trimmingCharacters(in: .whitespaces)
        if !region.isEmpty, !S3Endpoint.isValidRegion(region) {
            return String(localized: "Regions are lowercase letters, numbers and hyphens.")
        }
        if taken.contains(nameField.stringValue.trimmingCharacters(in: .whitespaces)) {
            return String(localized: "This replaces the service already saved under that name.")
        }
        return String(localized: "For MinIO, Cloudflare R2, Backblaze B2, a NAS and anything else that speaks S3. The keys stay in ~/.aws/credentials.")
    }
}
