import Testing
import AppKit
@testable import Strata

/// Uploads that must not be reported as done, or committed, when they weren't sent
/// whole. From the December 2026 review; see TODO.md.
@Suite("Upload commit safety")
struct UploadCommitSafetyTests {

    private let mebibyte = 1024 * 1024
    private let noRetries = RetryPolicy(maxAttempts: 1)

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

    private func file(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-safety-\(UUID().uuidString)")
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func s3() -> S3RESTClient {
        S3RESTClient(
            endpoint: S3Endpoint(region: "us-west-2"),
            credentialSource: Credentials(),
            session: ResumeStub.session(),
            retryPolicy: noRetries
        )
    }

    /// CompleteMultipartUpload can answer 200 and then put an error in the body.
    /// Trusting the status said "uploaded" for an object that doesn't exist.
    @Test("S3: a 200 that carries an error is a failed upload")
    func completionErrorInBody() async throws {
        let bucket = ResumeStub.host("s3commiterr")
        let url = try file(bytes: 6 * mebibyte)
        defer { try? FileManager.default.removeItem(at: url) }
        let state = UploadResumeState()
        await #expect(throws: (any Error).self) {
            try await s3().putObjectMultipart(bucket: bucket, key: "big", fileURL: url, contentType: nil, partSize: 5 * mebibyte, resume: state)
        }
        // The parts are still there, so Retry can finish the job.
        #expect(state.uploadID == "UP1")
    }

    @Test("S3: a file that changes while it's being sent is not committed")
    func s3ChangedMidUpload() async throws {
        let bucket = ResumeStub.host("s3edit")
        let host = "\(bucket).s3.us-west-2.amazonaws.com"
        let url = try file(bytes: 11 * mebibyte)
        defer { try? FileManager.default.removeItem(at: url) }
        ResumeStub.onRequest(to: host) { request in
            if request.partNumber == 1 { try? Data(repeating: 9, count: 6 * 1024 * 1024).write(to: url) }
        }
        await #expect(throws: (any Error).self) {
            try await s3().putObjectMultipart(bucket: bucket, key: "big", fileURL: url, contentType: nil, partSize: 5 * mebibyte)
        }
        #expect(!ResumeStub.requests(host).contains { $0.method == "POST" && $0.query.hasPrefix("uploadId") })
    }

    /// The old attempt's parts can't be used, and S3 bills for them until told.
    @Test("S3: retrying an edited file aborts the upload it can't reuse")
    func abortsStale() async throws {
        let bucket = ResumeStub.host("s3stale")
        let url = try file(bytes: 6 * mebibyte)
        defer { try? FileManager.default.removeItem(at: url) }
        let state = UploadResumeState()
        state.prepare(for: url, chunkSize: 5 * mebibyte)
        state.uploadID = "UP-STALE"
        try Data(repeating: 1, count: 7 * mebibyte).write(to: url)
        try await s3().putObjectMultipart(bucket: bucket, key: "big", fileURL: url, contentType: nil, partSize: 5 * mebibyte, resume: state)
        let requests = ResumeStub.requests("\(bucket).s3.us-west-2.amazonaws.com")
        #expect(requests.contains { $0.method == "DELETE" && $0.query.contains("UP-STALE") })
    }

    @Test("Azure: a file that changes while it's being sent is not committed")
    func azureChangedMidUpload() async throws {
        let account = ResumeStub.host("azedit")
        let host = "\(account).blob.core.windows.net"
        let url = try file(bytes: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        ResumeStub.onRequest(to: host) { request in
            if request.blockID != nil { try? Data(repeating: 9, count: 5).write(to: url) }
        }
        let client = AzureBlobRESTClient(
            endpoint: AzureStorageEndpoint(account: account), tokenSource: Token(),
            session: ResumeStub.session(), retryPolicy: noRetries
        )
        await #expect(throws: (any Error).self) {
            try await client.putBlockList(container: "c", key: "k", fileURL: url, contentType: nil, blockSize: 4, resume: UploadResumeState())
        }
        #expect(!ResumeStub.requests(host).contains { $0.query == "comp=blocklist" })
    }
}

@Suite("Landing downloads")
struct DownloadLandingTests {

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-land-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The name was free when the download was queued; someone has used it since.
    @Test("A file that appeared at the destination is kept")
    func keepsExisting() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let wanted = folder.appendingPathComponent("a.csv")
        let landing = try DownloadLanding(for: wanted)
        try Data("new".utf8).write(to: landing.stagedURL)
        try Data("mine".utf8).write(to: wanted)
        let placed = try landing.place(replacing: false, avoiding: [folder.appendingPathComponent("a 2.csv").standardizedFileURL.path])
        landing.discard()
        #expect(placed.lastPathComponent == "a 3.csv")
        #expect(try String(contentsOf: wanted, encoding: .utf8) == "mine")
        #expect(try String(contentsOf: placed, encoding: .utf8) == "new")
        #expect(!FileManager.default.fileExists(atPath: landing.stagedURL.path))
    }

    /// Keys are case-sensitive and most Macs' disks aren't, so `Report.csv` and
    /// `report.csv` are two objects headed for one file.
    @Test("Names differing only in case don't overwrite each other")
    func caseCollision() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var contents = Set<String>()
        for name in ["Report.csv", "report.csv"] {
            let landing = try DownloadLanding(for: folder.appendingPathComponent(name))
            defer { landing.discard() }
            try Data(name.utf8).write(to: landing.stagedURL)
            _ = try landing.place(replacing: false, avoiding: [])
        }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            contents.insert(try String(contentsOf: file, encoding: .utf8))
        }
        #expect(contents == ["Report.csv", "report.csv"])
    }

    @Test("A destination the user agreed to replace is replaced")
    func replaces() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let wanted = folder.appendingPathComponent("a.csv")
        try Data("old".utf8).write(to: wanted)
        let landing = try DownloadLanding(for: wanted)
        try Data("new".utf8).write(to: landing.stagedURL)
        let placed = try landing.place(replacing: true, avoiding: [])
        landing.discard()
        #expect(placed.lastPathComponent == "a.csv")
        #expect(try String(contentsOf: wanted, encoding: .utf8) == "new")
    }
}

/// The queue's promises to whoever is waiting on it.
@Suite("Transfer queue endings", .serialized)
@MainActor
struct TransferQueueEndingTests {

    private func enqueue(_ name: String, on queue: TransferQueue, provider: StubbornProvider, onFinish: ((Error?) -> Void)? = nil) {
        queue.enqueueDownload(
            object: StorageObject(key: name, size: 1),
            container: StorageContainer(name: "c"),
            to: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            provider: provider,
            onFinish: onFinish
        )
    }

    /// Finder waits on a file promise until it is told how it ended.
    @Test("Cancelling a transfer that hasn't started tells whoever is waiting")
    func cancelQueued() async throws {
        let queue = TransferQueue()
        let provider = StubbornProvider()
        defer { provider.release() }
        enqueue("a", on: queue, provider: provider)
        enqueue("b", on: queue, provider: provider)
        var ended = 0
        enqueue("c", on: queue, provider: provider) { error in
            ended += 1
            #expect(error != nil)
        }
        let waiting = try #require(queue.transfers.first { $0.key == "c" })
        #expect(waiting.state == .queued)
        queue.cancel(waiting)
        #expect(ended == 1)
    }

    /// A transfer that ignores cancellation used to hold up Quit for as long as it liked.
    @Test("Shutting down gives up at the timeout")
    func shutDownIsBounded() async {
        let queue = TransferQueue()
        let provider = StubbornProvider()
        enqueue("a", on: queue, provider: provider)
        try? await Task.sleep(for: .milliseconds(50))
        // Bounds the test itself if shutDown doesn't return on its own.
        let rescue = Task { try? await Task.sleep(for: .seconds(60)); provider.release() }
        let started = ContinuousClock.now
        await queue.shutDown(timeout: .milliseconds(200))
        #expect(ContinuousClock.now - started < .seconds(30))
        rescue.cancel()
        provider.release()
    }
}

@Suite("CLI timeouts")
struct CLITimeoutTests {
    /// A CLI that shrugs off SIGTERM must not hang every request waiting on a token.
    @Test("A command that ignores being asked to stop is killed", .timeLimit(.minutes(3)))
    func ignoresTerminate() async {
        let started = ContinuousClock.now
        await #expect(throws: CLIProcess.Failure.self) {
            _ = try await CLIProcess.run(
                binary: "/bin/sh",
                arguments: ["-c", "trap '' TERM; i=0; while [ $i -lt 120 ]; do sleep 1; i=$((i+1)); done"],
                timeout: .seconds(1)
            )
        }
        #expect(ContinuousClock.now - started < .seconds(60))
    }
}

/// Selection belongs to objects, not row numbers: Delete and Download act on it.
@Suite("Selection across sorting", .serialized)
@MainActor
struct SortSelectionTests {
    @Test("Sorting keeps the same objects selected")
    func keepsObjects() async {
        let provider = GatedProvider()
        let list = ObjectListViewController()
        list.loadViewIfNeeded()
        list.provider = provider
        list.location = BrowserLocation(container: "c", prefix: "")
        await provider.release(page: [
            StorageObject(key: "a", size: 30), StorageObject(key: "b", size: 20), StorageObject(key: "c", size: 10),
        ])
        await provider.finish()
        for _ in 0..<6000 where list.displayedObjects.count < 3 { try? await Task.sleep(for: .milliseconds(5)) }
        list.select(keys: ["a"])
        list.applySort(BrowseSort(key: .size, ascending: true))
        #expect(list.displayedObjects.map(\.key) == ["c", "b", "a"])
        #expect(list.selectedObjects().map(\.key) == ["a"])
        list.applySort(BrowseSort(key: .name, ascending: true))
        #expect(list.selectedObjects().map(\.key) == ["a"])
    }
}

/// A provider whose transfers ignore cancellation until released.
final class StubbornProvider: StorageProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var kind: ProviderKind { .azureBlob }
    var displayName: String { "stubborn" }

    func release() {
        let resume = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { waiting = [] }
            return waiting
        }
        resume.forEach { $0.resume() }
    }

    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        await waitForRelease()
    }

    private func waitForRelease() async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if !released { waiting.append(continuation) }
                return released
            }
            if now { continuation.resume() }
        }
    }

    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] { [] }
    func listContainers() async throws -> [StorageContainer] { [] }
    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata { throw CancellationError() }
    func objectURL(forKey key: String, in container: StorageContainer) -> URL? { nil }
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws { await waitForRelease() }
    func delete(key: String, in container: StorageContainer) async throws {}
    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] { [] }
    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery { .unknown }
}
