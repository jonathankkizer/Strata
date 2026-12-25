import Foundation

/// Azure Blob Storage provider. No official Azure SDK for Swift exists, so this
/// sits on a thin REST client over URLSession — which is an advantage: controlling
/// exactly which REST operation each call uses is what makes deterministic event
/// prediction possible. Reads (list) are wired; writes come next.
final class AzureBlobProvider: StorageProvider {
    let kind: ProviderKind = .azureBlob
    let displayName: String
    let endpoint: AzureStorageEndpoint

    private let client: AzureBlobRESTClient
    private let tokenSource: (any AzureTokenSource)?
    /// Set when the key is for this one alone, and couldn't list it.
    private let onlyContainer: String?

    /// Bearer/Entra calls require this header or the service rejects the token
    /// ("Authentication scheme Bearer is not supported in this version").
    static let minimumBearerAPIVersion = "2021-12-02"

    init(
        displayName: String,
        endpoint: AzureStorageEndpoint,
        tokenSource: any AzureTokenSource,
        apiVersion: String = AzureBlobProvider.minimumBearerAPIVersion,
        session: URLSession = .strataPrivate
    ) {
        self.displayName = displayName
        self.endpoint = endpoint
        self.tokenSource = tokenSource
        self.onlyContainer = nil
        self.client = AzureBlobRESTClient(
            endpoint: endpoint,
            tokenSource: tokenSource,
            apiVersion: apiVersion,
            session: session
        )
    }

    /// With a key somebody entered.
    init(endpoint: AzureStorageEndpoint, secret: SavedSecret, container: String?, session: URLSession = .strataPrivate) {
        self.displayName = endpoint.account
        self.endpoint = endpoint
        self.tokenSource = nil
        self.onlyContainer = container
        self.client = AzureBlobRESTClient(endpoint: endpoint, credential: AzureSavedKey(account: endpoint.account, secret: secret), session: session)
    }

    /// The sign-in that's been used, once one has.
    func directory() async -> AzureDirectory? {
        guard let token = try? await tokenSource?.token(asOf: Date()), let subscription = token.subscription, let tenant = token.tenant else { return nil }
        return AzureDirectory(subscription: subscription, tenant: tenant)
    }

    func listContainers() async throws -> [StorageContainer] {
        if let onlyContainer { return [StorageContainer(name: onlyContainer)] }
        return try await client.listAllContainers()
    }

    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] {
        try await client.listAllBlobs(inContainer: container.name, prefix: prefix, delimiter: "/")
    }

    func listObjects(
        in container: StorageContainer,
        prefix: String,
        onPage: @escaping @Sendable ([StorageObject]) async -> Void
    ) async throws {
        _ = try await client.listAllBlobs(inContainer: container.name, prefix: prefix, delimiter: "/", onPage: onPage)
    }

    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata {
        try await client.fetchProperties(container: container.name, blobKey: object.key)
    }

    func objectURL(forKey key: String, in container: StorageContainer) -> URL? {
        endpoint.url(container: container.name, key: key)
    }

    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        try await client.downloadBlob(container: container.name, key: key, to: destinationURL, onProgress: onProgress)
    }

    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, resume: DownloadResumeState, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        try await client.downloadBlob(container: container.name, key: key, to: destinationURL, resume: resume, onProgress: onProgress)
    }

    func delete(key: String, in container: StorageContainer) async throws {
        try await client.deleteBlob(container: container.name, key: key)
    }

    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] {
        // No delimiter: the service stops collapsing folders and returns every blob
        // beneath the prefix, however deep.
        try await client.listAllBlobs(inContainer: container.name, prefix: prefix, delimiter: nil)
    }

    func createFolder(key: String, in container: StorageContainer) async throws {
        try await client.createFolder(container: container.name, key: key)
    }

    func copy(fromKey source: String, in sourceContainer: StorageContainer, toKey key: String, in container: StorageContainer, replacesExisting: Bool, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        try await client.copyBlob(fromContainer: sourceContainer.name, key: source, toContainer: container.name, key: key, replacesExisting: replacesExisting, onProgress: onProgress)
    }

    func temporaryLink(forKey key: String, in container: StorageContainer, expiresIn: TimeInterval) async throws -> TemporaryLink {
        // As on S3: the link is made without looking, so look first.
        _ = try await client.fetchProperties(container: container.name, blobKey: key)
        return try await client.temporaryLink(container: container.name, key: key, expiresIn: expiresIn)
    }

    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery {
        await retention.value {
            let policy = try await client.retentionPolicy()
            return DeletionRecovery.from(
                versioningEnabled: policy.versioningEnabled,
                retentionDays: policy.retentionDays
            )
        }
    }

    /// Retention is an account-level setting, so it is read once and reused for every
    /// container — and a failure is remembered too, rather than re-asking for a
    /// permission the user has already been refused.
    private let retention = RecoveryCache()

    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        try await upload(from: fileURL, toKey: key, in: container, contentType: contentType, plan: plan, resumeState: nil, onProgress: onProgress)
    }

    /// Uncommitted blocks expire on their own after a week, so abandoning an upload
    /// here needs no request (the default `abandonUpload` does nothing).
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, resume: UploadResumeState, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        try await upload(from: fileURL, toKey: key, in: container, contentType: contentType, plan: plan, resumeState: resume, onProgress: onProgress)
    }

    private func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, resumeState: UploadResumeState?, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        // The plan's predicted operation is the source of truth so the emitted
        // event matches what the UI showed the user before they confirmed.
        switch plan.azureCommitAPI {
        case .putBlockList:
            try await client.putBlockList(container: container.name, key: key, fileURL: fileURL, contentType: contentType, replacesExisting: plan.replacesExisting, resume: resumeState, onProgress: onProgress)
        default:
            try await client.putBlob(container: container.name, key: key, fileURL: fileURL, contentType: contentType, replacesExisting: plan.replacesExisting, onProgress: onProgress)
        }
    }
}
