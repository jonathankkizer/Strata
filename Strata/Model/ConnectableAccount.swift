import Foundation

/// One row in the connect picker, in terms the picker can render without knowing which
/// cloud produced it.
///
/// The two providers enumerate very different things — Azure storage accounts come from
/// the Resource Manager, S3 "accounts" are profiles parsed out of `~/.aws/config` — but
/// the choice being offered is the same shape: a name, something to tell it apart by,
/// and occasionally a badge worth calling out.
struct ConnectableAccount: Sendable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    /// The line under the name: subscription and location for Azure, how the profile
    /// authenticates for S3.
    var detail: String
    /// Shown as a pill when present. Azure uses it for Data Lake (hierarchical
    /// namespace) accounts, which behave differently enough to be worth flagging.
    var badge: String?

    /// Which Azure sign-in it came from.
    var directory: AzureDirectory?
    /// Entered by hand, so it can be changed and forgotten by hand.
    var isSaved = false

    init(name: String, detail: String, badge: String? = nil, directory: AzureDirectory? = nil, isSaved: Bool = false) {
        self.isSaved = isSaved
        self.directory = directory
        self.name = name
        self.detail = detail
        self.badge = badge
    }
}

/// The rows for the picker, and a word about anything that kept it from being all of
/// them.
struct ConnectableAccountList: Sendable {
    var accounts: [ConnectableAccount]
    var note: String?
    var noteDetail: String?

    init(_ accounts: [ConnectableAccount], note: String? = nil, noteDetail: String? = nil) {
        self.accounts = accounts
        self.note = note
        self.noteDetail = noteDetail
    }

    /// Everything there is to choose from: accounts with a saved key, then whatever the
    /// sign-in can see. One that's both is listed as the first, since that's how it opens.
    ///
    /// Not being signed in is no reason to hide the saved ones.
    static func load(
        _ kind: ProviderKind,
        saved: SavedAccountStore = SavedAccountStore(),
        signedIn: (ProviderKind) async throws -> ConnectableAccountList = signedIn
    ) async throws -> ConnectableAccountList {
        let own = saved.accounts.filter { $0.account.kind == kind }.map(ConnectableAccount.init(saved:))
        do {
            var list = try await signedIn(kind)
            let names = Set(own.map(\.name))
            list.accounts = own + list.accounts.filter { !names.contains($0.name) }
            return list
        } catch where !own.isEmpty && !(error is CancellationError) {
            return ConnectableAccountList(own, note: SignIn.offered(for: error, kind: kind, name: nil) == nil
                ? StorageErrorText.summary(for: error, kind: kind) : String(localized: "Sign in to see the rest of your accounts."))
        }
    }

    static func signedIn(_ kind: ProviderKind) async throws -> ConnectableAccountList {
        switch kind {
        case .azureBlob: ConnectableAccountList(azure: try await AzureSignIns.storageAccounts())
        case .s3: ConnectableAccountList(AWSConfigFile.profilesOnDisk().map(ConnectableAccount.init(awsProfile:)))
        case .s3Compatible: ConnectableAccountList(S3ServiceStore().services.map(ConnectableAccount.init(service:)))
        }
    }

    init(azure listing: StorageAccountListing) {
        accounts = listing.accounts.map(ConnectableAccount.init(azure:))
        guard let first = listing.unreadable.first else { return }
        note = listing.unreadable.count == 1
            ? String(localized: "Accounts in \u{201C}\(first.displayName)\u{201D} couldn\u{2019}t be read.")
            : String(localized: "Accounts in \(listing.unreadable.count) subscriptions couldn\u{2019}t be read.")
        noteDetail = listing.unreadable.map(\.displayName).joined(separator: "\n")
    }
}

extension ConnectableAccount {
    init(azure account: StorageAccountRef) {
        self.init(
            name: account.name,
            detail: String(localized: "\(account.subscriptionName) \u{00B7} \(account.location)"),
            badge: account.isHierarchicalNamespace ? String(localized: "Data Lake") : nil,
            directory: account.directory
        )
    }

    init(saved: SavedAccount) {
        self.init(name: saved.account.name, detail: saved.detail, isSaved: true)
    }

    init(service: S3Service) {
        let port = service.endpoint.port.map { ":\($0)" } ?? ""
        self.init(name: service.name, detail: String(localized: "\(service.endpoint.host ?? "")\(port) \u{00B7} \(service.profile ?? String(localized: "Access keys"))"), isSaved: true)
    }

    init(awsProfile profile: AWSProfile) {
        self.init(
            name: profile.name,
            detail: profile.summary,
            // Worth flagging because it's the one that expires: an SSO session that has
            // lapsed fails at connect time, and `aws sso login` is the fix.
            badge: profile.isSSO ? "SSO" : nil
        )
    }
}
