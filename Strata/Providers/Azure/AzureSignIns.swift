import Foundation

/// Every Azure sign-in the CLI holds, and the storage accounts all of them can see.
///
/// A token is for one directory, so asking with only the selected one left out every
/// account in the others.
enum AzureSignIns {

    struct Login: Sendable, Hashable {
        var directory: AzureDirectory
        var tenantName: String
        var user: String
    }

    /// One login for each person and directory in `az account list`, the selected one
    /// first.
    static func logins(from data: Data) throws -> [Login] {
        struct Entry: Decodable {
            struct User: Decodable { var name: String? }
            var id: String
            var tenantId: String
            var tenantDisplayName: String?
            var isDefault: Bool?
            var user: User?
        }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { throw AzureCLIError.malformedResponse }
        var seen = Set<[String]>()
        return (entries.filter { $0.isDefault == true } + entries.filter { $0.isDefault != true }).compactMap { entry in
            let user = entry.user?.name ?? ""
            guard seen.insert([entry.tenantId, user]).inserted else { return nil }
            return Login(
                directory: AzureDirectory(subscription: entry.id, tenant: entry.tenantId),
                tenantName: entry.tenantDisplayName ?? entry.tenantId, user: user
            )
        }
    }

    typealias Listing = @Sendable (Login) async throws -> StorageAccountListing

    static func storageAccounts(
        run: @Sendable ([String]) async throws -> Data = { try await AzureCLI.run($0) },
        list: @escaping Listing = { login in
            try await AzureManagementClient(tokenSource: AzureCLITokenProvider(configuration: .init(
                subscription: login.directory.subscription, resource: AzureAuth.managementResource
            ))).listAllStorageAccounts()
        }
    ) async throws -> StorageAccountListing {
        let logins = try logins(from: try await run(["account", "list", "--output", "json", "--only-show-errors"]))
        // Signed out, `az` says so only in a warning and answers with an empty list.
        guard !logins.isEmpty else { throw AzureCLIError.signInRequired(AzureSignInHint()) }

        let replies = await withTaskGroup(of: (Int, Result<StorageAccountListing, any Error>).self) { group in
            for (index, login) in logins.enumerated() {
                group.addTask {
                    do { return (index, .success(try await list(login))) } catch { return (index, .failure(error)) }
                }
            }
            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }
        try Task.checkCancellation()

        var merged = StorageAccountListing(accounts: [], unreadable: [])
        var names = Set<String>(), failure: (any Error)?
        for (index, login) in logins.enumerated() {
            switch replies[index] {
            case .success(let listing):
                merged.unreadable += listing.unreadable
                for var account in listing.accounts where names.insert(account.name).inserted {
                    account.directory = login.directory
                    merged.accounts.append(account)
                }
            case .failure(let error):
                failure = failure ?? error
                merged.unreadable.append(AzureSubscription(subscriptionId: login.directory.tenant, displayName: login.tenantName))
            case nil:
                break
            }
        }
        if merged.accounts.isEmpty, let failure { throw failure }
        merged.accounts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return merged
    }
}
