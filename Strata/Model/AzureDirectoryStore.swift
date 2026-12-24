import Foundation

/// Which of the Azure sign-ins on this Mac an account belongs to.
///
/// `az` can hold several at once and has one of them selected. Without saying which, every
/// account was asked for with whatever Terminal had selected last, so switching there broke
/// saved places here.
struct AzureDirectory: Codable, Hashable, Sendable {
    /// Any subscription of the right sign-in: `az` finds both the person and the tenant
    /// from it.
    var subscription: String
    var tenant: String
}

/// The directories of accounts that have been connected to, by account name. Those are
/// unique across all of Azure, so the name is enough.
struct AzureDirectoryStore {
    private static let key = "AzureDirectories"
    var defaults: UserDefaults = .strata

    private var all: [String: AzureDirectory] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: AzureDirectory].self, from: $0) } ?? [:]
    }

    func directory(for account: String) -> AzureDirectory? { all[account] }

    func save(_ directory: AzureDirectory, for account: String) {
        var directories = all
        guard directories[account] != directory else { return }
        directories[account] = directory
        if let data = try? JSONEncoder().encode(directories) { defaults.set(data, forKey: Self.key) }
    }
}
