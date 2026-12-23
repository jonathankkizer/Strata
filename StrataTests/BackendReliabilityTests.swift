import Testing
import Foundation
@testable import Strata

/// From Gemini's half of the December 2026 review.
@Suite("Readable errors")
struct ReadableErrorTests {

    @Test("No service failure shows a Swift type name", arguments: [
        S3Error.noSuchBucket("b"), .wrongRegion(bucket: "b", correctRegion: "eu-west-1"),
        .httpError(status: 412, code: nil, message: nil), .httpError(status: 403, code: "InvalidObjectState", message: nil),
        .malformedResponse, .notHTTPResponse,
    ] as [any Error] + [
        AzureBlobError.httpError(status: 409, code: "Odd", message: "<Error/>"), AzureBlobError.malformedResponse,
        AzureManagementError.managementForbidden, AzureManagementError.httpError(status: 500, message: ""),
        DownloadSessionError.notHTTPResponse,
    ])
    func readable(error: any Error) {
        let text = StorageErrorText.message(for: error, kind: .s3).full
        #expect(!text.contains("Strata.") && !text.contains("error 1"), "\(text)")
    }

    @Test("An unfamiliar code is kept, so it can be looked up")
    func keepsCode() {
        let text = StorageErrorText.summary(for: AzureBlobError.httpError(status: 409, code: "Odd", message: ""), kind: .azureBlob)
        #expect(text.contains("Odd"))
    }

    /// A HEAD has no body, so the code arrives only in a header.
    @Test("Azure's reason is read from the header when there's no body")
    func headerCode() {
        let firewall = AzureBlobRESTClient.error(status: 403, body: "", account: "a", headerCode: "AuthorizationFailure")
        #expect(firewall as? StorageProviderError == .networkRestricted(account: "a"))
        let expired = AzureBlobRESTClient.error(status: 403, body: "", account: "a", headerCode: "AuthenticationFailed")
        #expect(expired as? StorageProviderError == .unauthorized)
    }

    @Test("S3's right region is read from the body when there's no header")
    func regionInBody() throws {
        let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 400, httpVersion: nil, headerFields: nil)!
        let body = "<Error><Code>AuthorizationHeaderMalformed</Code><Region>eu-west-1</Region></Error>"
        let error = S3RESTClient.error(status: 400, body: body, bucket: "my.bucket", response: response, signedRegion: "us-east-1")
        guard case S3Error.wrongRegion(_, "eu-west-1") = error else {
            Issue.record("got \(error)")
            return
        }
    }
}

@Suite("Backend limits and retries")
struct BackendLimitTests {

    @Test("Azure blocks grow so a huge file fits in 50,000 of them")
    func blockSize() {
        let mebibyte = 1024 * 1024
        #expect(AzureBlobRESTClient.effectiveBlockSize(requested: 8 * mebibyte, fileSize: 1 << 30) == 8 * mebibyte)
        let huge: Int64 = 2 << 40
        let size = AzureBlobRESTClient.effectiveBlockSize(requested: 8 * mebibyte, fileSize: huge)
        #expect(size % mebibyte == 0)
        #expect((huge + Int64(size) - 1) / Int64(size) <= 50_000)
        // Small ones used by tests are left alone.
        #expect(AzureBlobRESTClient.effectiveBlockSize(requested: 4, fileSize: 12) == 4)
    }

    @Test("A signed host includes a port that isn't the scheme's own")
    func hostPort() {
        let signer = SigV4Signer(region: "us-east-1")
        let credentials = AWSCredentials(accessKeyID: "A", secretAccessKey: "s", sessionToken: nil, expiration: nil)
        func host(_ url: String) -> String? {
            signer.sign(URLRequest(url: URL(string: url)!), payload: .empty, credentials: credentials, date: Date())
                .value(forHTTPHeaderField: "host")
        }
        #expect(host("http://localhost:9000/b") == "localhost:9000")
        #expect(host("https://s3.amazonaws.com:443/b") == "s3.amazonaws.com")
        #expect(host("https://s3.amazonaws.com/b") == "s3.amazonaws.com")
    }

    @Test("A late refusal of old credentials keeps the new ones")
    func invalidateOnlyOld() async throws {
        let runs = Counter()
        let provider = AWSCLICredentialProvider(configuration: .init(profile: "p")) { _ in
            runs.increment()
            return Data(#"{"Version":1,"AccessKeyId":"A","SecretAccessKey":"s"}"#.utf8)
        }
        let before = Date()
        _ = try await provider.credentials()
        await provider.invalidate(issuedBefore: before)
        _ = try await provider.credentials()
        #expect(runs.value == 1)
        await provider.invalidate(issuedBefore: Date())
        _ = try await provider.credentials()
        #expect(runs.value == 2)
    }

    private struct Token: AzureTokenSource {
        func token(asOf now: Date) async throws -> AzureAccessToken {
            AzureAccessToken(accessToken: "t", expiresOn: now.addingTimeInterval(3600), tenant: nil, subscription: nil)
        }
    }

    private func management(_ host: String) -> AzureManagementClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ManagementStub.self]
        return AzureManagementClient(
            tokenSource: Token(), session: URLSession(configuration: configuration),
            baseURL: URL(string: "https://\(host)")!, retryPolicy: RetryPolicy(maxAttempts: 2, baseDelay: .milliseconds(1))
        )
    }

    @Test("A throttled subscription is asked again")
    func managementRetries() async throws {
        #expect(try await management("throttled.example").listAllStorageAccounts().accounts.map(\.name) == ["acct"])
    }

    @Test("A subscription that can't be read is named, not dropped")
    func partialListing() async throws {
        let listing = try await management("partial.example").listAllStorageAccounts()
        #expect(listing.accounts.map(\.name) == ["acct"])
        #expect(listing.unreadable.map(\.displayName) == ["Locked"])
        #expect(ConnectableAccountList(azure: listing).note == "Accounts in \u{201C}Locked\u{201D} couldn\u{2019}t be read.")
    }

    @Test("When no subscription can be read, that's an error and not an empty list")
    func managementAllFail() async {
        await #expect(throws: AzureManagementError.self) { _ = try await management("broken.example").listAllStorageAccounts() }
    }

    @Test("Stopping a delete reports no failures")
    func stopIsNotFailure() async {
        let plan = DeletionPlan.make(selection: (1...20).map { StorageObject(key: "f\($0)") })
        let run = DeletionRun(provider: SlowDeleter(), container: StorageContainer(name: "c"), plan: plan)
        let task = Task { await run.run { _ in } }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await task.value.isEmpty)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// `throttled…` answers the first storage-account request with 429; `broken…` always 500.
private final class ManagementStub: URLProtocol {
    private static let throttled = Counter()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        var status = 200
        var body = #"{"value":[{"subscriptionId":"s","displayName":"S"}]}"#
        if url.host == "partial.example" {
            body = #"{"value":[{"subscriptionId":"s","displayName":"S"},{"subscriptionId":"locked","displayName":"Locked"}]}"#
        }
        if url.path.hasSuffix("/storageAccounts") {
            if url.path.contains("/locked/") { status = 403 }
            body = #"{"value":[{"id":"/subscriptions/s/resourceGroups/g/x","name":"acct"}]}"#
            if url.host == "broken.example" { status = 500 }
            if url.host == "throttled.example" {
                Self.throttled.increment()
                if Self.throttled.value == 1 { status = 429 }
            }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private struct SlowDeleter: StorageProvider {
    var kind: ProviderKind { .s3 }
    var displayName: String { "slow" }
    func delete(key: String, in container: StorageContainer) async throws { try await Task.sleep(for: .seconds(30)) }
    func listContainers() async throws -> [StorageContainer] { [] }
    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] { [] }
    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata { throw CancellationError() }
    func objectURL(forKey key: String, in container: StorageContainer) -> URL? { nil }
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] { [] }
    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery { .unknown }
}
