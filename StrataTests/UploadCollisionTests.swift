import Testing
import AppKit
@testable import Strata

/// Uploading onto something that's already there. From the December 2026 review.
@Suite("Upload collisions")
struct UploadCollisionTests {

    private let container = StorageContainer(name: "c")

    private func planned(_ key: String, root: String? = nil) -> PlannedUpload {
        PlannedUpload(url: URL(fileURLWithPath: "/tmp/x"), key: key, plan: UploadPlan(byteCount: 1, target: .s3), contentType: nil, root: root)
    }

    @Test("Finds what's there, what's queued, and nothing else")
    func existing() async {
        let provider = StoreProvider(keys: ["logs/a", "logs/z"])
        let found = await UploadCollisions.existing(
            among: [planned("logs/a"), planned("logs/b"), planned("logs/c")],
            in: container, provider: provider, queued: ["logs/c", "logs/other"]
        )
        #expect(found == ["logs/a", "logs/c"])
    }

    @Test("A big dropped folder is checked with a listing, not a request per file")
    func bigFolder() async {
        let provider = StoreProvider(keys: ["p/f/3", "p/f/unrelated"])
        let items = (0..<200).map { planned("p/f/\($0)", root: "p/f/") }
        let found = await UploadCollisions.existing(among: items, in: container, provider: provider)
        #expect(found == ["p/f/3"])
        #expect(provider.headCount == 0)
    }

    @Test("Skip, replace and keep both each do what they say")
    func resolutions() async {
        let items = [planned("d/a.csv"), planned("d/b.csv")]
        let taken: @Sendable (String) async -> Bool = { ["d/a.csv", "d/a 2.csv"].contains($0) }

        let skipped = await UploadCollisions.resolve(items, existing: ["d/a.csv"], by: .skip, isTaken: taken)
        #expect(skipped.map(\.key) == ["d/b.csv"])

        let replaced = await UploadCollisions.resolve(items, existing: ["d/a.csv"], by: .replace, isTaken: taken)
        #expect(replaced.map(\.key) == ["d/a.csv", "d/b.csv"])
        // Only the one that was asked about may overwrite anything.
        #expect(replaced.map(\.plan.replacesExisting) == [true, false])

        let both = await UploadCollisions.resolve(items, existing: ["d/a.csv"], by: .keepBoth, isTaken: taken)
        #expect(both.map(\.key) == ["d/a 3.csv", "d/b.csv"])
        #expect(both.allSatisfy { !$0.plan.replacesExisting })
    }

    @Test("Two files with one name in the same batch are both kept")
    func duplicatesInBatch() async {
        let resolved = await UploadCollisions.resolve(
            [planned("data.csv"), planned("data.csv")], existing: ["data.csv"], by: .replace, isTaken: { _ in false }
        )
        #expect(resolved.map(\.key) == ["data.csv", "data 2.csv"])
        #expect(resolved.map(\.plan.replacesExisting) == [true, false])
    }
}

/// The same rule, enforced by the service: `If-None-Match: *` on whichever request
/// creates the object, and only when replacing wasn't agreed to.
@Suite("Conditional uploads")
struct ConditionalUploadTests {

    private struct Token: AzureTokenSource {
        func token(asOf now: Date) async throws -> AzureAccessToken {
            AzureAccessToken(accessToken: "t", expiresOn: now.addingTimeInterval(3600), tenant: nil, subscription: nil)
        }
    }

    private struct Credentials: AWSCredentialSource {
        func credentials(asOf now: Date) async throws -> AWSCredentials {
            AWSCredentials(accessKeyID: "AKIA", secretAccessKey: "s", sessionToken: nil, expiration: nil)
        }
    }

    @Test("Every way of writing an object carries the condition", arguments: [true, false])
    func condition(replaces: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-cond-\(UUID().uuidString)")
        try Data(repeating: 7, count: 6 * 1024 * 1024).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let expected: String? = replaces ? nil : "*"

        for threshold in [Int64(1024), 1 << 40] {   // staged, then single-shot
            let bucket = ResumeStub.host("s3cond")
            var plan = UploadPlan(byteCount: 6 * 1024 * 1024, target: .s3, singleShotThreshold: threshold)
            plan.replacesExisting = replaces
            let s3 = S3Provider(profile: "p", region: "us-west-2", credentialSource: Credentials(), session: ResumeStub.session())
            try await s3.upload(from: url, toKey: "k", in: StorageContainer(name: bucket), contentType: nil, plan: plan, onProgress: nil)
            #expect(ResumeStub.requests("\(bucket).s3.us-west-2.amazonaws.com").last?.ifNoneMatch == expected)

            let account = ResumeStub.host("azcond")
            plan = UploadPlan(byteCount: 6 * 1024 * 1024, target: .azureBlob(endpoint: .blob), singleShotThreshold: threshold)
            plan.replacesExisting = replaces
            let azure = AzureBlobProvider(displayName: account, endpoint: AzureStorageEndpoint(account: account), tokenSource: Token(), session: ResumeStub.session())
            try await azure.upload(from: url, toKey: "k", in: container, contentType: nil, plan: plan, onProgress: nil)
            #expect(ResumeStub.requests("\(account).blob.core.windows.net").last?.ifNoneMatch == expected)
        }
    }

    private let container = StorageContainer(name: "c")

    @Test("The services' refusals read as a name that's taken")
    func refusals() {
        let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 412, httpVersion: nil, headerFields: nil)!
        let s3 = S3RESTClient.error(status: 412, body: "<Error><Code>PreconditionFailed</Code></Error>", bucket: "b", response: response, signedRegion: "us-east-1")
        #expect(s3 as? StorageProviderError == .alreadyExists)
        let azure = AzureBlobRESTClient.error(status: 409, body: "<Error><Code>BlobAlreadyExists</Code></Error>", account: "a")
        #expect(azure as? StorageProviderError == .alreadyExists)
    }
}

@Suite("Switching accounts", .serialized)
@MainActor
struct AccountSwitchTests {

    /// A slow account answering late used to list its buckets under the new one's name.
    @Test("An account that answers late doesn't take over the window")
    func lateAnswer() async {
        let saved = StrataDefaults.lastAccount
        defer { StrataDefaults.lastAccount = saved }
        let slow = StoreProvider(keys: [], containers: ["slow-bucket"], delay: .milliseconds(300))
        let fast = StoreProvider(keys: [], containers: ["fast-bucket"])
        let browser = BrowserSplitViewController()
        browser.makeProvider = { $0.name == "slow" ? slow : fast }
        browser.loadViewIfNeeded()
        browser.connect(account: ProviderAccount(kind: .s3, name: "slow"))
        browser.connect(account: ProviderAccount(kind: .s3, name: "fast"))
        for _ in 0..<6000 where slow.answers == 0 || browser.sidebar.containers.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // Long enough for the late answer to have been acted on, if it were going to be.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(browser.sidebar.containers.map(\.name) == ["fast-bucket"])
    }
}

/// Holds a fixed set of keys and answers HEAD with a 404 for the rest.
final class StoreProvider: StorageProvider, @unchecked Sendable {
    private let keys: Set<String>
    private let names: [String]
    private let delay: Duration
    private let lock = NSLock()
    private var heads = 0
    var headCount: Int { lock.withLock { heads } }
    private var answered = 0
    /// How many times it has been asked for its buckets and replied.
    var answers: Int { lock.withLock { answered } }

    init(keys: Set<String>, containers: [String] = [], delay: Duration = .zero) {
        self.keys = keys
        names = containers
        self.delay = delay
    }

    var kind: ProviderKind { .s3 }
    var displayName: String { "store" }

    func listContainers() async throws -> [StorageContainer] {
        try? await Task.sleep(for: delay)
        lock.withLock { answered += 1 }
        return names.map { StorageContainer(name: $0) }
    }
    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata {
        lock.withLock { heads += 1 }
        guard keys.contains(object.key) else { throw S3Error.httpError(status: 404, code: nil, message: nil) }
        return ObjectMetadata(size: 1, contentType: nil, storageClass: nil, etag: nil, lastModified: nil, blobType: nil, custom: [:])
    }
    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] {
        keys.filter { $0.hasPrefix(prefix) }.map { StorageObject(key: $0, size: 1) }
    }
    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] { [] }
    func objectURL(forKey key: String, in container: StorageContainer) -> URL? { nil }
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {}
    func delete(key: String, in container: StorageContainer) async throws {}
    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery { .unknown }
}
