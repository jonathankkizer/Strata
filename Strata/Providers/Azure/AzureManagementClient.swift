import Foundation

/// A subscription visible to the signed-in identity.
struct AzureSubscription: Sendable, Hashable, Identifiable {
    var id: String { subscriptionId }
    var subscriptionId: String
    var displayName: String
}

/// A storage account discovered via the management plane, with enough context to
/// connect to its data plane and to predict events (the HNS flag decides DFS
/// `FlushWithClose` vs flat `PutBlockList`).
struct StorageAccountRef: Sendable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    var resourceGroup: String
    var location: String
    var subscriptionId: String
    var subscriptionName: String
    var isHierarchicalNamespace: Bool
    /// The sign-in that found it.
    var directory: AzureDirectory?
}

/// What could be listed, and how much couldn't: without the second part, a list that's
/// missing an account looks the same as one that isn't.
struct StorageAccountListing: Sendable {
    var accounts: [StorageAccountRef]
    /// Subscriptions whose accounts couldn't be read.
    var unreadable: [AzureSubscription]
}

enum AzureManagementError: Error, Sendable {
    case notHTTPResponse
    /// A valid token, but the identity can't read management resources (no reader
    /// role at the subscription/tenant). Distinct from the data-plane 403.
    case managementForbidden
    case unauthorized
    case httpError(status: Int, message: String)
    case malformedResponse
}

/// Reads the Azure Resource Manager (ARM) API to enumerate subscriptions and
/// storage accounts, so the user can pick an account from a list instead of
/// typing its name. Read-only: the app never mutates management resources.
///
/// This is a different audience than the blob data plane — it needs a token minted
/// for `AzureAuth.managementResource`, so callers pass a management-scoped
/// `AzureTokenSource` (an `AzureCLITokenProvider` configured with that resource).
struct AzureManagementClient: Sendable {

    let tokenSource: any AzureTokenSource
    let session: URLSession
    /// Overridable for sovereign clouds.
    let baseURL: URL
    let retryPolicy: RetryPolicy

    /// Subscriptions asked about at once. A large tenant has dozens, and asking about
    /// all of them together is what gets a client throttled.
    private static let concurrency = 8

    private static let subscriptionsAPIVersion = "2020-01-01"
    private static let storageAPIVersion = "2023-01-01"
    /// Backstop against an endless nextLink loop.
    private static let maxPages = 1000

    init(
        tokenSource: any AzureTokenSource,
        session: URLSession = .strataPrivate,
        baseURL: URL = URL(string: "https://management.azure.com")!,
        retryPolicy: RetryPolicy = .standard
    ) {
        self.tokenSource = tokenSource
        self.session = session
        self.baseURL = baseURL
        self.retryPolicy = retryPolicy
    }

    // MARK: - Subscriptions

    /// Every subscription the identity can see.
    func listSubscriptions() async throws -> [AzureSubscription] {
        var url: URL? = baseURL
            .appendingPathComponent("subscriptions")
            .appending(queryItems: [URLQueryItem(name: "api-version", value: Self.subscriptionsAPIVersion)])

        var results: [AzureSubscription] = []
        var page = 0
        while let next = url, page < Self.maxPages {
            let data = try await get(next)
            let decoded = try Self.decode(SubscriptionListResponse.self, from: data)
            results.append(contentsOf: decoded.value.map {
                AzureSubscription(subscriptionId: $0.subscriptionId, displayName: $0.displayName ?? $0.subscriptionId)
            })
            url = nextPageURL(decoded.nextLink)
            page += 1
        }
        return results
    }

    // MARK: - Storage accounts

    /// Storage accounts within one subscription.
    func listStorageAccounts(in subscription: AzureSubscription) async throws -> [StorageAccountRef] {
        var url: URL? = baseURL
            .appendingPathComponent("subscriptions/\(subscription.subscriptionId)/providers/Microsoft.Storage/storageAccounts")
            .appending(queryItems: [URLQueryItem(name: "api-version", value: Self.storageAPIVersion)])

        var results: [StorageAccountRef] = []
        var page = 0
        while let next = url, page < Self.maxPages {
            let data = try await get(next)
            let decoded = try Self.decode(StorageAccountListResponse.self, from: data)
            for item in decoded.value {
                results.append(StorageAccountRef(
                    name: item.name,
                    resourceGroup: Self.resourceGroup(fromID: item.id) ?? "",
                    location: item.location ?? "",
                    subscriptionId: subscription.subscriptionId,
                    subscriptionName: subscription.displayName,
                    isHierarchicalNamespace: item.properties?.isHnsEnabled ?? false
                ))
            }
            url = nextPageURL(decoded.nextLink)
            page += 1
        }
        return results
    }

    /// Every storage account across every visible subscription, enumerated
    /// concurrently. A subscription that can't be read is reported rather than failing
    /// the whole listing, but if that leaves nothing at all the reason is thrown: an
    /// empty list would say there are no accounts.
    func listAllStorageAccounts() async throws -> StorageAccountListing {
        let subscriptions = try await listSubscriptions()

        typealias Reply = (subscription: AzureSubscription, result: Result<[StorageAccountRef], any Error>)
        let (accounts, unreadable, failure) = await withTaskGroup(of: Reply.self) { group in
            var remaining = subscriptions.makeIterator()
            func addNext() {
                guard let subscription = remaining.next() else { return }
                group.addTask {
                    do { return (subscription, .success(try await listStorageAccounts(in: subscription))) }
                    catch { return (subscription, .failure(error)) }
                }
            }
            for _ in 0..<Self.concurrency { addNext() }
            var all: [StorageAccountRef] = []
            var unreadable: [AzureSubscription] = []
            var failure: (any Error)?
            for await reply in group {
                switch reply.result {
                case .success(let batch): all.append(contentsOf: batch)
                case .failure(let error):
                    unreadable.append(reply.subscription)
                    failure = failure ?? error
                }
                addNext()
            }
            return (all, unreadable, failure)
        }
        try Task.checkCancellation()
        if accounts.isEmpty, let failure { throw failure }

        return StorageAccountListing(
            accounts: accounts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            unreadable: unreadable.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        )
    }

    // MARK: - Transport

    /// A page's `nextLink`, followed only when it stays on this client's own host
    /// over https. The link arrives in a response body and the follow-up request
    /// attaches the management-plane Bearer token — so a link pointing anywhere
    /// else ends the pagination rather than forwarding the token there.
    func nextPageURL(_ nextLink: String?) -> URL? {
        guard let nextLink,
              let url = URL(string: nextLink),
              url.scheme == "https",
              url.host == baseURL.host else { return nil }
        return url
    }

    private func get(_ url: URL) async throws -> Data {
        let started = Date()
        do {
            return try await retryPolicy.run { try await getOnce(url) }
        } catch AzureManagementError.unauthorized {
            await tokenSource.invalidate(issuedBefore: started)
            return try await retryPolicy.run { try await getOnce(url) }
        }
    }

    private func getOnce(_ url: URL) async throws -> Data {
        let token = try await tokenSource.token(asOf: Date())
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AzureManagementError.notHTTPResponse
        }
        switch http.statusCode {
        case 200..<300:
            return data
        case 401:
            throw AzureManagementError.unauthorized
        case 403:
            throw AzureManagementError.managementForbidden
        default:
            let message = String(data: data, encoding: .utf8) ?? ""
            let error = AzureManagementError.httpError(status: http.statusCode, message: message)
            guard RetryPolicy.isTransient(status: http.statusCode) else { throw error }
            throw TransientFailure(underlying: error, retryAfter: RetryPolicy.retryAfter(from: http))
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch is DecodingError {
            throw AzureManagementError.malformedResponse
        }
    }

    /// Pulls the resource group out of an ARM resource ID:
    /// `/subscriptions/{sub}/resourceGroups/{rg}/providers/…`. Case-insensitive on
    /// the segment name, as ARM IDs vary.
    static func resourceGroup(fromID id: String) -> String? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let index = parts.firstIndex(where: { $0.caseInsensitiveCompare("resourceGroups") == .orderedSame }),
              index + 1 < parts.count else { return nil }
        return parts[index + 1]
    }
}

// MARK: - ARM JSON shapes
//
// ARM list endpoints wrap results in `{ "value": [...], "nextLink": "..." }`.

private struct SubscriptionListResponse: Decodable {
    let value: [Subscription]
    let nextLink: String?

    struct Subscription: Decodable {
        let subscriptionId: String
        let displayName: String?
    }
}

private struct StorageAccountListResponse: Decodable {
    let value: [Account]
    let nextLink: String?

    struct Account: Decodable {
        let id: String
        let name: String
        let location: String?
        let properties: Properties?

        struct Properties: Decodable {
            let isHnsEnabled: Bool?
        }
    }
}
