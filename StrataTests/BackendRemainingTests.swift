import CryptoKit
import Foundation
import Testing
@testable import Strata

/// The backend half of the December 2026 review's leftovers (TODO.md D1–D9).

@Suite("Sending chunks at the same time")
struct ChunkedUploadTests {

    private actor Traffic {
        var now = 0, most = 0, sent: [Int] = []
        func begin(_ index: Int) { now += 1; most = max(most, now); sent.append(index) }
        func end() { now -= 1 }
    }

    private func file(_ bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-chunks-\(UUID().uuidString)")
        try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: url)
        return url
    }

    @Test("A few go at once, each with its own bytes, and progress only goes up")
    func parallel() async throws {
        let url = try file(95)
        defer { try? FileManager.default.removeItem(at: url) }
        let whole = try Data(contentsOf: url)
        let traffic = Traffic(), progress = ProgressRecorder()
        let chunks = ChunkedUpload(fileURL: url, fileSize: 95, chunkSize: 10, parallelism: 3)
        #expect(chunks.chunkCount == 10)

        try await chunks.run(isSent: { $0 == 1 }, onProgress: { sent, _ in progress.record(sent) }) { index, data, _ in
            await traffic.begin(index)
            #expect(data == whole[(index * 10)..<min(index * 10 + 10, 95)])
            try await Task.sleep(for: .milliseconds(20))
            await traffic.end()
        }
        #expect(await traffic.most == 3)
        #expect(await traffic.sent.sorted() == [0, 2, 3, 4, 5, 6, 7, 8, 9])
        let (last, monotonic) = progress.snapshot()
        #expect(last == 95 && monotonic)
        #expect(progress.first == 10)   // the chunk already there counts from the start
    }

    @Test("A failure stops the rest before it is reported")
    func failure() async throws {
        let url = try file(100)
        defer { try? FileManager.default.removeItem(at: url) }
        let traffic = Traffic()
        await #expect(throws: StorageProviderError.unauthorized) {
            try await ChunkedUpload(fileURL: url, fileSize: 100, chunkSize: 10, parallelism: 4).run(isSent: { _ in false }, onProgress: nil) { index, _, _ in
                await traffic.begin(index)
                if index == 1 { throw StorageProviderError.unauthorized }
                try? await Task.sleep(for: .seconds(30))
                await traffic.end()
            }
        }
        #expect(await traffic.sent.count <= 5)
        #expect(await traffic.now == 1)   // the one that failed; the others were stopped and waited for
    }

    @Test("Huge chunks go one at a time, to keep memory in hand")
    func memory() {
        let url = URL(fileURLWithPath: "/dev/null")
        #expect(ChunkedUpload(fileURL: url, fileSize: 0, chunkSize: 8 << 20).parallelism == 4)
        #expect(ChunkedUpload(fileURL: url, fileSize: 0, chunkSize: 512 << 20).parallelism == 1)
    }

    @Test("A file that got shorter is noticed")
    func shrank() async throws {
        let url = try file(15)
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: StorageProviderError.sourceChanged) {
            try await ChunkedUpload(fileURL: url, fileSize: 20, chunkSize: 10).run(isSent: { _ in false }, onProgress: nil) { _, _, _ in }
        }
    }
}

@Suite("Finishing a multipart upload")
struct LostReplyTests {

    private func upload(host: String) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-lost-\(UUID().uuidString)")
        try Data(repeating: 7, count: 6 << 20).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let client = S3RESTClient(endpoint: S3Endpoint(region: "us-west-2"), credentialSource: FixedCredentials(),
                                  session: S3Stub.session(), retryPolicy: RetryPolicy(maxAttempts: 1))
        try await client.putObjectMultipart(bucket: host, key: "big", fileURL: url, contentType: nil, partSize: 5 << 20)
    }

    @Test("An upload S3 has already finished counts as finished")
    func landed() async throws { try await upload(host: "lostreply") }

    @Test("Somebody else's object at the key doesn't")
    func notOurs() async throws {
        await #expect(throws: S3Error.self) { try await upload(host: "lostother") }
    }

    @Test("The ETag matches S3's own arithmetic")
    func etag() {
        // md5("") twice over, then md5 of those two digests.
        let empty = "\"d41d8cd98f00b204e9800998ecf8427e\""
        let digest = Data(Insecure.MD5.hash(data: Data())) + Data(Insecure.MD5.hash(data: Data()))
        let expected = Insecure.MD5.hash(data: digest).map { String(format: "%02x", $0) }.joined()
        #expect(S3RESTClient.multipartETag(parts: [(2, empty), (1, empty)]) == "\"\(expected)-2\"")
        #expect(S3RESTClient.multipartETag(parts: [(1, "\"not-an-md5\"")]) == nil)
    }
}

@Suite("Deleting many S3 objects at once")
struct BatchDeleteTests {

    @Test("One request, and only the refusals come back")
    func batch() async throws {
        let provider = S3Provider(profile: "p", region: "us-west-2", credentialSource: FixedCredentials(), session: S3Stub.session())
        let plan = DeletionPlan.make(selection: ["a&b", "keep", "c", "bell\u{7}"].map { StorageObject(key: $0) })
        let progress = ProgressRecorder()
        let failures = await DeletionRun(provider: provider, container: StorageContainer(name: "batchdel"), plan: plan)
            .run { progress.record(Int64($0)) }
        #expect(failures.map(\.key) == ["keep"])
        #expect(progress.last == 4)
        let requests = S3Stub.requests("batchdel.s3.us-west-2.amazonaws.com")
        let posts = requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 1)
        #expect(posts.first?.value(forHTTPHeaderField: "Content-MD5") != nil)
        // XML has no way to write the bell character, so that key went by itself.
        #expect(requests.filter { $0.httpMethod == "DELETE" }.map { $0.url?.path } == ["/bell\u{7}"])
    }

    @Test("Keys survive the trip through XML")
    func escaping() {
        let xml = S3RESTClient.deletionXML(keys: ["a&<b>", "line\rfeed"])
        #expect(xml.contains("<Key>a&amp;&lt;b&gt;</Key>"))
        #expect(xml.contains("<Key>line&#13;feed</Key>"))
        #expect(!S3RESTClient.isRepresentableInXML("bell\u{7}"))
    }
}

@Suite("Listing leftovers")
struct ListingLeftoverTests {

    private func parse(_ blobs: String, folder: String?) throws -> [String] {
        try BlobListXMLParser(hidingMarkerFor: folder)
            .parse(Data("<EnumerationResults><Blobs>\(blobs)</Blobs><NextMarker/></EnumerationResults>".utf8)).objects.map(\.key)
    }

    @Test("A folder's own marker isn't a row in it, but a folder delete still sees it")
    func marker() throws {
        let blobs = "<Blob><Name>logs/</Name><Properties><Content-Length>0</Content-Length></Properties></Blob><Blob><Name>logs/a</Name></Blob>"
        #expect(try parse(blobs, folder: "logs/") == ["logs/a"])
        #expect(try parse(blobs, folder: nil) == ["logs/", "logs/a"])
    }

    @Test("Names Azure had to encode are decoded, and the rest left alone")
    func encodedNames() throws {
        let blobs = "<Blob><Name Encoded=\"true\">odd%EF%BF%BEname</Name></Blob><Blob><Name>100%25</Name></Blob><BlobPrefix><Name Encoded=\"true\">p%07/</Name></BlobPrefix>"
        #expect(try parse(blobs, folder: "") == ["odd\u{FFFE}name", "100%25", "p\u{7}/"])
    }

    @Test("China's regions are on their own domain")
    func china() {
        let endpoint = S3Endpoint(region: "cn-north-1")
        #expect(endpoint.serviceURL.host == "s3.cn-north-1.amazonaws.com.cn")
        #expect(endpoint.bucketURL("logs").host == "logs.s3.cn-north-1.amazonaws.com.cn")
        #expect(S3Endpoint(region: "eu-west-1").bucketURL("logs").host == "logs.s3.eu-west-1.amazonaws.com")
    }

    @Test("Where a bucket lives is asked of the one endpoint that knows")
    func location() async throws {
        let client = S3RESTClient(endpoint: S3Endpoint(region: "us-west-2"), credentialSource: FixedCredentials(), session: S3Stub.session())
        #expect(try await client.bucketRegion(bucket: "whereami") == "eu-west-1")
    }
}

@Suite("What a folder upload leaves out")
struct SkippedFileTests {
    @Test("Hidden files, dead links and links elsewhere are counted; Finder litter isn't")
    func survey() throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent("strata-skip-\(UUID().uuidString)")
        let tree = base.appendingPathComponent("tree")
        try manager.createDirectory(at: tree.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        for name in ["tree/a.txt", "tree/.env", "tree/.DS_Store", "tree/.git/objects/1", "tree/.git/objects/2", "elsewhere.txt"] {
            try Data("x".utf8).write(to: base.appendingPathComponent(name))
        }
        try manager.createSymbolicLink(at: tree.appendingPathComponent("dead"), withDestinationURL: base.appendingPathComponent("gone"))
        try manager.createSymbolicLink(at: tree.appendingPathComponent("away.txt"), withDestinationURL: base.appendingPathComponent("elsewhere.txt"))

        let (planned, skipped) = UploadPlanning.survey(urls: [tree], prefix: "", target: .s3)
        #expect(planned.map(\.key) == ["tree/a.txt"])
        #expect(skipped.hidden.sorted() == [".env", ".git"])
        #expect(skipped.unreadable == ["dead"])
        #expect(skipped.outside == ["away.txt"])
        #expect(skipped.explanation.contains("Hidden: .env, .git"))
    }

    @Test("A folder that can't be opened is counted")
    func locked() throws {
        let manager = FileManager.default
        let tree = manager.temporaryDirectory.appendingPathComponent("strata-lock-\(UUID().uuidString)")
        let locked = tree.appendingPathComponent("locked")
        try manager.createDirectory(at: locked, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? manager.removeItem(at: tree)
        }
        #expect(UploadPlanning.survey(urls: [tree], prefix: "", target: .s3).skipped.unreadable == ["locked"])
    }
}

@Suite("Downloads are quarantined")
struct QuarantineTests {
    private func isQuarantined(_ url: URL) throws -> Bool {
        var fresh = URL(fileURLWithPath: url.path)
        fresh.removeAllCachedResourceValues()
        return try fresh.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
    }

    @Test("Placed new, or over a file that wasn't", arguments: [false, true])
    func placed(replacing: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("strata-quarantine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("run.command")
        if replacing { try Data("old".utf8).write(to: destination) }
        let landing = try DownloadLanding(for: destination)
        defer { landing.discard() }
        try Data("new".utf8).write(to: landing.stagedURL)
        let url = try landing.place(replacing: replacing, avoiding: [])
        #expect(try Data(contentsOf: url) == Data("new".utf8))
        #expect(try isQuarantined(url))
    }
}

@Suite("Stopping while credentials are fetched")
struct ImpatientCallerTests {
    @Test("A cancelled caller leaves at once; the refresh carries on for the others")
    func cancelledCaller() async throws {
        // Held open by the test, not by a delay: on a busy machine any delay can run out
        // before the cancelled caller has been scheduled.
        let runs = Runs()
        let provider = AWSCLICredentialProvider { _ in
            await runs.add()
            for _ in 0..<6000 where await !runs.mayFinish { try await Task.sleep(for: .milliseconds(5)) }
            await runs.finish()
            return Data(#"{"Version":1,"AccessKeyId":"AKIA","SecretAccessKey":"s"}"#.utf8)
        }
        let impatient = Task { try await provider.credentials() }
        for _ in 0..<6000 where await runs.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let patient = Task { try await provider.credentials() }
        impatient.cancel()
        await #expect(throws: CancellationError.self) { _ = try await impatient.value }
        #expect(await !runs.finished, "the cancelled caller waited for the refresh")
        await runs.release()
        #expect(try await patient.value.accessKeyID == "AKIA")
        #expect(await runs.count == 1)
    }

    private actor Runs {
        var count = 0, mayFinish = false, finished = false
        func add() { count += 1 }
        func release() { mayFinish = true }
        func finish() { finished = true }
    }
}

// MARK: - Fixtures

private struct FixedCredentials: AWSCredentialSource {
    func credentials(asOf now: Date) async throws -> AWSCredentials {
        AWSCredentials(accessKeyID: "AKIA", secretAccessKey: "s", sessionToken: nil, expiration: nil)
    }
}

/// Answers by bucket: `lostreply` and `lostother` have lost track of the upload when asked
/// to complete it, and hold our object and somebody else's; `batchdel` refuses `keep`.
private final class S3Stub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [S3Stub.self]
        return URLSession(configuration: configuration)
    }
    static func requests(_ host: String) -> [URLRequest] { lock.withLock { log[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!, host = url.host ?? "", query = url.query(percentEncoded: true) ?? ""
        Self.lock.withLock { Self.log[host, default: []].append(request) }
        let partETag = "\"d41d8cd98f00b204e9800998ecf8427e\""
        var status = 200, headers: [String: String] = [:], body = ""
        switch request.httpMethod {
        case "POST" where query.hasPrefix("uploads"): body = "<R><UploadId>U</UploadId></R>"
        case "PUT": headers["ETag"] = partETag
        case "POST" where query.hasPrefix("uploadId"):
            status = 404
            body = "<Error><Code>NoSuchUpload</Code></Error>"
        case "HEAD":
            headers["ETag"] = host.hasPrefix("lostreply")
                ? S3RESTClient.multipartETag(parts: [(1, partETag), (2, partETag)])! : "\"other-2\""
        case "POST" where query.hasPrefix("delete"):
            body = "<DeleteResult><Error><Key>keep</Key><Code>AccessDenied</Code><Message>No</Message></Error></DeleteResult>"
        case "GET" where query.hasPrefix("location"):
            if host == "s3.amazonaws.com", url.path == "/whereami" { body = "<LocationConstraint>EU</LocationConstraint>" } else { status = 400 }
        default: status = 204
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
