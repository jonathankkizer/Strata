import Foundation

/// Remembers which region each bucket lives in.
///
/// `ListBuckets` is global but every object operation is regional, so the region for a
/// given bucket isn't known until something asks. Rather than paying a
/// `GetBucketLocation` round trip before every first use, the provider optimistically
/// tries the configured region and learns from the failure — S3 reports the correct
/// region on a mismatch, which is what `S3Error.wrongRegion` carries.
private actor BucketRegionCache {
    private var byBucket: [String: String] = [:]

    func region(for bucket: String) -> String? { byBucket[bucket] }

    func remember(_ region: String, for bucket: String) { byBucket[bucket] = region }
}

/// Amazon S3, over the hand-rolled SigV4 REST client.
///
/// Credentials come from the AWS CLI's own resolution (`AWSCLICredentialProvider`), so
/// profiles, SSO sessions and assume-role all work exactly as they do in the terminal —
/// the same piggyback principle as the Azure side's `az` dependency.
final class S3Provider: StorageProvider {

    /// Amazon's own, or something else that speaks its protocol.
    let kind: ProviderKind
    /// The AWS profile name, or the name an S3-compatible service was saved under; what
    /// the window title and favorites record.
    let displayName: String

    private let baseEndpoint: S3Endpoint
    private let credentialSource: any AWSCredentialSource
    /// Injectable so tests can drive the region-learning logic through a stubbed
    /// transport; `URLProtocol.registerClass` does not reliably reach `URLSession.shared`.
    private let session: URLSession
    private let regions = BucketRegionCache()
    /// Set when the keys are for this one alone, and couldn't list it.
    private let onlyBucket: String?

    init(
        profile: String,
        region: String = "us-east-1",
        customHost: URL? = nil,
        serviceName: String? = nil,
        onlyBucket: String? = nil,
        credentialSource: (any AWSCredentialSource)? = nil,
        session: URLSession = .strataPrivate
    ) {
        self.kind = serviceName == nil ? .s3 : .s3Compatible
        self.displayName = serviceName ?? profile
        self.baseEndpoint = S3Endpoint(region: region, customHost: customHost)
        self.credentialSource = credentialSource
            ?? AWSCLICredentialProvider(configuration: .init(profile: profile))
        self.session = session
        self.onlyBucket = onlyBucket
    }

    /// Kept so existing call sites that only have a display name still compile; the
    /// profile *is* the display name.
    convenience init(displayName: String) {
        self.init(profile: displayName)
    }

    // MARK: - Reads

    func listContainers() async throws -> [StorageContainer] {
        if let onlyBucket { return [StorageContainer(name: onlyBucket)] }
        // ListBuckets is a global operation — no per-bucket region involved.
        return try await client(for: baseEndpoint).listBuckets()
    }

    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] {
        try await withRegionalClient(for: container.name) { client in
            try await client.listAllObjects(bucket: container.name, prefix: prefix)
        }
    }

    func listObjects(
        in container: StorageContainer,
        prefix: String,
        onPage: @escaping @Sendable ([StorageObject]) async -> Void
    ) async throws {
        // A wrong-region answer comes on the first request, before any page has been
        // handed over, so the regional retry can't deliver a page twice.
        _ = try await withRegionalClient(for: container.name) { client in
            try await client.listAllObjects(bucket: container.name, prefix: prefix, onPage: onPage)
        }
    }

    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata {
        try await withRegionalClient(for: container.name) { client in
            try await client.headObject(bucket: container.name, key: object.key)
        }
    }

    func objectURL(forKey key: String, in container: StorageContainer) -> URL? {
        // The canonical `s3://bucket/key` URI: what every AWS tool accepts, and stable
        // regardless of which regional endpoint we happen to be talking to.
        var components = URLComponents()
        components.scheme = "s3"
        components.host = container.name
        components.path = "/" + key
        return components.url
    }

    func download(
        fromKey key: String,
        in container: StorageContainer,
        to destinationURL: URL,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await download(fromKey: key, in: container, to: destinationURL, resumeState: nil, onProgress: onProgress)
    }

    func download(
        fromKey key: String,
        in container: StorageContainer,
        to destinationURL: URL,
        resume: DownloadResumeState,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await download(fromKey: key, in: container, to: destinationURL, resumeState: resume, onProgress: onProgress)
    }

    private func download(
        fromKey key: String,
        in container: StorageContainer,
        to destinationURL: URL,
        resumeState: DownloadResumeState?,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await withRegionalClient(for: container.name) { client in
            try await client.downloadObject(
                bucket: container.name,
                key: key,
                to: destinationURL,
                resume: resumeState,
                onProgress: onProgress
            )
        }
    }

    func delete(key: String, in container: StorageContainer) async throws {
        try await withRegionalClient(for: container.name) { client in
            try await client.deleteObject(bucket: container.name, key: key)
        }
    }

    let deletionBatchSize = S3RESTClient.deletionBatchSize

    func delete(keys: [String], in container: StorageContainer) async throws -> [String: any Error] {
        try await withRegionalClient(for: container.name) { client in
            try await client.deleteObjects(bucket: container.name, keys: keys)
        }
    }

    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] {
        // No delimiter: S3 stops synthesising CommonPrefixes and returns every key
        // beneath the prefix, however deep.
        try await withRegionalClient(for: container.name) { client in
            try await client.listAllObjects(bucket: container.name, prefix: prefix, delimiter: nil)
        }
    }

    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery {
        // Versioning is a per-bucket setting, so the cache is keyed by bucket — unlike
        // Azure, where retention is one account-wide service property.
        await recovery.value(for: container.name) {
            let versioned = try await self.withRegionalClient(for: container.name) { client in
                try await client.bucketVersioningEnabled(bucket: container.name)
            }
            // S3 has no soft-delete window; a version either survives the delete or
            // there was never one to survive.
            return DeletionRecovery.from(versioningEnabled: versioned, retentionDays: nil)
        }
    }

    private let recovery = RecoveryCache()

    // MARK: - Writes

    func upload(
        from fileURL: URL,
        toKey key: String,
        in container: StorageContainer,
        contentType: String?,
        plan: UploadPlan,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await upload(from: fileURL, toKey: key, in: container, contentType: contentType, plan: plan, resumeState: nil, onProgress: onProgress)
    }

    func upload(
        from fileURL: URL,
        toKey key: String,
        in container: StorageContainer,
        contentType: String?,
        plan: UploadPlan,
        resume: UploadResumeState,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await upload(from: fileURL, toKey: key, in: container, contentType: contentType, plan: plan, resumeState: resume, onProgress: onProgress)
    }

    /// Aborts the multipart upload a failed transfer was holding open for a retry, so
    /// its parts stop costing money.
    func abandonUpload(_ resume: UploadResumeState, key: String, in container: StorageContainer) async {
        guard let uploadID = resume.uploadID else { return }
        resume.reset()
        try? await withRegionalClient(for: container.name) { client in
            await client.abortDetached(bucket: container.name, key: key, uploadID: uploadID)
        }
    }

    private func upload(
        from fileURL: URL,
        toKey key: String,
        in container: StorageContainer,
        contentType: String?,
        plan: UploadPlan,
        resumeState: UploadResumeState?,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        try await withRegionalClient(for: container.name) { client in
            // The plan is the source of truth, so the object is written by the operation
            // whose event the UI already predicted. Choosing differently here would make
            // the prediction a lie.
            if plan.usesMultipleRequests {
                try await client.putObjectMultipart(
                    bucket: container.name,
                    key: key,
                    fileURL: fileURL,
                    contentType: contentType,
                    partSize: Int(plan.singleShotThreshold),
                    replacesExisting: plan.replacesExisting,
                    resume: resumeState,
                    onProgress: onProgress
                )
            } else {
                try await client.putObject(
                    bucket: container.name,
                    key: key,
                    fileURL: fileURL,
                    contentType: contentType,
                    replacesExisting: plan.replacesExisting,
                    onProgress: onProgress
                )
            }
        }
    }

    func copy(fromKey source: String, in sourceContainer: StorageContainer, toKey key: String, in container: StorageContainer, replacesExisting: Bool, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        // The buckets may be in different regions: each request goes to its own, and S3
        // fetches the bytes from one to the other.
        let copied = try await withRegionalClient(for: sourceContainer.name) { client in
            try await client.copySource(bucket: sourceContainer.name, key: source)
        }
        try await withRegionalClient(for: container.name) { client in
            try await client.copyObject(
                from: copied, toBucket: container.name, key: key, replacesExisting: replacesExisting,
                readTags: {
                    try await self.withRegionalClient(for: sourceContainer.name) { client in
                        try await client.objectTags(bucket: sourceContainer.name, key: source)
                    }
                },
                onProgress: onProgress
            )
        }
    }

    func temporaryLink(forKey key: String, in container: StorageContainer, expiresIn: TimeInterval) async throws -> TemporaryLink {
        try await withRegionalClient(for: container.name) { client in
            // Signing asks nothing of S3, so without this a link to something that's gone,
            // or signed for the wrong region, would only fail for whoever it was sent to.
            _ = try await client.headObject(bucket: container.name, key: key)
            return try await client.temporaryLink(bucket: container.name, key: key, expiresIn: expiresIn)
        }
    }

    // MARK: - Region resolution

    private func client(for endpoint: S3Endpoint) -> S3RESTClient {
        S3RESTClient(endpoint: endpoint, credentialSource: credentialSource, session: session)
    }

    /// Runs `body` against the right regional endpoint for `bucket`.
    ///
    /// First use of a bucket optimistically assumes the profile's region. If it lives
    /// elsewhere, S3 says so — verified against live S3, that arrives as a 403 carrying
    /// `x-amz-bucket-region` rather than a redirect — and the operation is retried once
    /// against the correct region, which is then remembered for the session.
    ///
    /// Retried exactly once: a second `wrongRegion` would mean S3 is contradicting
    /// itself, and looping on that would be worse than surfacing it.
    private func withRegionalClient<T>(
        for bucket: String,
        _ body: (S3RESTClient) async throws -> T
    ) async throws -> T {
        let knownRegion = await regions.region(for: bucket)
        let endpoint = knownRegion.map { baseEndpoint.with(region: $0) } ?? baseEndpoint

        do {
            return try await body(client(for: endpoint))
        } catch let error as S3Error {
            guard case let .wrongRegion(_, correctRegion) = error,
                  let correctRegion,
                  correctRegion != endpoint.region,
                  // The redirect's region is a server-supplied string headed for host
                  // position; a value that can't be a region must not be adopted.
                  S3Endpoint.isValidRegion(correctRegion) else {
                throw error
            }
            await regions.remember(correctRegion, for: bucket)
            return try await body(client(for: baseEndpoint.with(region: correctRegion)))
        }
    }
}
