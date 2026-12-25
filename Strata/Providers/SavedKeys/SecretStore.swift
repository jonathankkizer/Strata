import Foundation
import Security

/// The secret half of an account somebody typed in.
enum AccountSecret: Codable, Hashable, Sendable {
    case awsKeys(id: String, secret: String)
    case azureKey(String)
    /// The query string of a shared access signature, without a leading `?`.
    case azureSAS(String)
}

/// Somewhere to keep secrets. The Keychain, except in the unit tests.
protocol SecretStore: Sendable {
    func secret(for account: ProviderAccount) throws -> AccountSecret?
    func save(_ secret: AccountSecret, for account: ProviderAccount) throws
    func remove(for account: ProviderAccount) throws
}

struct KeychainError: LocalizedError, Equatable {
    var status: OSStatus
    var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
        return String(localized: "The Keychain wouldn\u{2019}t do that: \(reason)")
    }
}

/// Generic passwords in the login keychain, readable by Strata alone unless somebody says
/// otherwise. Never synchronised to other devices.
struct KeychainSecretStore: SecretStore {
    var service = "com.kizersolutions.strata"

    private func query(_ account: ProviderAccount) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account.id]
    }

    func secret(for account: ProviderAccount) throws -> AccountSecret? {
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw KeychainError(status: status) }
        return try? JSONDecoder().decode(AccountSecret.self, from: data)
    }

    func save(_ secret: AccountSecret, for account: ProviderAccount) throws {
        let value: [CFString: Any] = [kSecValueData: try JSONEncoder().encode(secret)]
        var status = SecItemUpdate(query(account) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            // What Keychain Access lists it as.
            let new = query(account).merging(value) { $1 }.merging([kSecAttrLabel: "Strata: \(account.name)"]) { $1 }
            status = SecItemAdd(new as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func remove(for account: ProviderAccount) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: AccountSecret] = [:]
    func secret(for account: ProviderAccount) -> AccountSecret? { lock.withLock { secrets[account.id] } }
    func save(_ secret: AccountSecret, for account: ProviderAccount) { lock.withLock { secrets[account.id] = secret } }
    func remove(for account: ProviderAccount) { lock.withLock { secrets[account.id] = nil } }
}

enum Secrets {
    /// The tests run inside the app, and have no business in anybody's Keychain.
    static let shared: any SecretStore = UpdateCoordinator.isRunningTests ? MemorySecretStore() : KeychainSecretStore()
}

/// One account's secret, read once and kept until the service refuses it.
actor SavedSecret {
    nonisolated let account: ProviderAccount
    private let store: any SecretStore
    private var cached: AccountSecret?
    private var cachedAt = Date.distantPast

    init(account: ProviderAccount, store: any SecretStore = Secrets.shared) {
        self.account = account
        self.store = store
    }

    /// One that hasn't been saved yet, to find out whether it works.
    init(account: ProviderAccount, trying secret: AccountSecret) {
        self.account = account
        let store = MemorySecretStore()
        store.save(secret, for: account)
        self.store = store
    }

    func value() throws -> AccountSecret {
        if let cached { return cached }
        guard let secret = try store.secret(for: account) else { throw SavedKeyError.missing(account) }
        cached = secret
        cachedAt = Date()
        return secret
    }

    func forget(readBefore date: Date) { if cachedAt <= date { cached = nil } }
}

/// What can go wrong with a key somebody typed in, which is nothing to do with signing in
/// or with roles.
enum SavedKeyError: Error, Equatable {
    case missing(ProviderAccount)
    case refused(ProviderAccount)
    case expired(ProviderAccount, Date)
    case notAllowed(ProviderAccount)
    /// A shared access signature can't sign another.
    case cannotMakeLinks(ProviderAccount)

    /// Whether another key is what's needed.
    var wantsNewKey: Bool {
        switch self {
        case .missing, .refused, .expired: true
        case .notAllowed, .cannotMakeLinks: false
        }
    }
}

extension SavedKeyError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .missing(let account): String(localized: "The key for \u{201C}\(account.name)\u{201D} isn\u{2019}t in the Keychain any more.")
        case .refused(let account): String(localized: "The key for \u{201C}\(account.name)\u{201D} wasn\u{2019}t accepted.")
        case .expired(let account, let date): String(localized: "The shared access signature for \u{201C}\(account.name)\u{201D} ran out on \(date.formatted(date: .abbreviated, time: .shortened)).")
        case .notAllowed(let account): String(localized: "The key for \u{201C}\(account.name)\u{201D} doesn\u{2019}t allow this.")
        case .cannotMakeLinks: String(localized: "A shared access signature can\u{2019}t be used to make links.")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .missing, .refused, .expired: String(localized: "Choose Go \u{25B8} Update Key\u{2026} to enter another.")
        case .notAllowed: String(localized: "Its permissions were chosen when it was made, or the account may not allow keys. Whoever manages the account can say.")
        case .cannotMakeLinks: String(localized: "Connect with the account key, or by signing in.")
        }
    }
}
