import Foundation

/// An account connected to with a key rather than a sign-in: everything about it but the
/// key, which is in the Keychain.
struct SavedAccount: Codable, Hashable, Sendable {
    enum Method: String, Codable, Sendable { case accessKeys, accountKey, sharedAccessSignature }

    var account: ProviderAccount
    var method: Method
    var region: String?
    /// The only container the key is for. Such a key can't list the others, so somebody has
    /// to say.
    var container: String?
    var expires: Date?

    var detail: String {
        var parts: [String] = switch method {
        case .accessKeys: [String(localized: "Access keys")]
        case .accountKey: [String(localized: "Account key")]
        case .sharedAccessSignature: [String(localized: "Shared access signature")]
        }
        if let container { parts.append(container) }
        if let region { parts.append(region) }
        if let expires { parts.append(String(localized: "until \(expires.formatted(date: .abbreviated, time: .omitted))")) }
        return parts.joined(separator: " \u{00B7} ")
    }
}

struct SavedAccountStore: Sendable {
    private static let key = "SavedAccounts"
    // Unchecked for the reason `UserDefaults.strata` gives.
    nonisolated(unsafe) var defaults: UserDefaults = .strata
    var secrets: any SecretStore = Secrets.shared

    var accounts: [SavedAccount] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return ((try? JSONDecoder().decode([SavedAccount].self, from: data)) ?? [])
            .sorted { $0.account.name.localizedStandardCompare($1.account.name) == .orderedAscending }
    }

    subscript(account: ProviderAccount) -> SavedAccount? { accounts.first { $0.account == account } }

    /// The key first: an account without one is worse than a key nothing mentions.
    func save(_ saved: SavedAccount, secret: AccountSecret) throws {
        try secrets.save(secret, for: saved.account)
        write(accounts.filter { $0.account != saved.account } + [saved])
    }

    func remove(_ account: ProviderAccount) throws {
        try secrets.remove(for: account)
        write(accounts.filter { $0.account != account })
    }

    private func write(_ accounts: [SavedAccount]) {
        if let data = try? JSONEncoder().encode(accounts) { defaults.set(data, forKey: Self.key) }
    }
}
