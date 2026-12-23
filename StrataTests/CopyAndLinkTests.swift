import Foundation
import Testing
@testable import Strata

@Suite("Signed links")
struct SignedLinkTests {

    /// The first is the example in AWS's own SigV4 documentation; the second is what
    /// botocore signs for the same request with a session token.
    @Test("S3 links match the reference implementation", arguments: [
        (nil, "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"),
        ("to/ken+=", "b8bbf905bbc98bfd8feeb179219f567840e262e8949d181aded6b69ccee11441"),
    ] as [(String?, String)])
    func s3(token: String?, signature: String) throws {
        let credentials = AWSCredentials(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", sessionToken: token, expiration: nil)
        let date = try #require(ISO8601DateFormatter().date(from: "2013-05-24T00:00:00Z"))
        let url = SigV4Signer(region: "us-east-1").presign(URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!, credentials: credentials, date: date, expiresIn: 86400)
        #expect(url.absoluteString.hasSuffix("&X-Amz-Signature=\(signature)"))
        #expect(url.absoluteString.contains("X-Amz-Expires=86400"))
    }

    /// Generated with Microsoft's Python SDK (azure-storage-blob 12.15.0).
    @Test("Azure links match the reference implementation")
    func azure() throws {
        let key = try #require(AzureBlobRESTClient.DelegationKey(xml: Self.delegation))
        let query = AzureBlobRESTClient.signedLinkQuery(account: "acct", container: "box", key: "logs/a file+\u{FC}.txt", delegation: key, start: "2026-01-01T00:00:00Z", expiry: "2026-01-01T01:00:00Z")
        #expect(StrictPercentEncoding.query(query) == "st=2026-01-01T00%3A00%3A00Z&se=2026-01-01T01%3A00%3A00Z&sp=r&spr=https&sv=2021-12-02&sr=b&skoid=oid-1&sktid=tid-1&skt=2026-01-01T00%3A00%3A00Z&ske=2026-01-02T00%3A00%3A00Z&sks=b&skv=2021-12-02&sig=xCZq1%2B%2FYgnxOP7JGnfWQJB%2FhXb6k2f0lpNyON4Warek%3D")
    }

    private static let delegation = "<?xml version=\"1.0\" encoding=\"utf-8\"?><UserDelegationKey><SignedOid>oid-1</SignedOid><SignedTid>tid-1</SignedTid><SignedStart>2026-01-01T00:00:00Z</SignedStart><SignedExpiry>2026-01-02T00:00:00Z</SignedExpiry><SignedService>b</SignedService><SignedVersion>2021-12-02</SignedVersion><Value>c2VjcmV0LWtleQ==</Value></UserDelegationKey>"

    @Test("An Azure link asks for a key covering its own lifetime, and is for the one blob")
    func azureRequest() async throws {
        let host = "linkacct.blob.core.windows.net"
        ScriptedCloud.answer(host) { $0.httpMethod == "POST" ? .init(body: Self.delegation) : .init(headers: ["Content-Length": "3"]) }
        let provider = AzureBlobProvider(displayName: "linkacct", endpoint: AzureStorageEndpoint(account: "linkacct"), tokenSource: ScriptedCloud.Entra(), session: ScriptedCloud.session)
        let link = try await provider.temporaryLink(forKey: "a b.txt", in: StorageContainer(name: "box"), expiresIn: 3600)
        #expect(link.url.absoluteString.hasPrefix("https://\(host)/box/a%20b.txt?st="))
        #expect(abs(link.expires.timeIntervalSinceNow - 3600) < 60)
        let post = try #require(ScriptedCloud.requests(host).last)
        #expect(post.url?.query(percentEncoded: true) == "restype=service&comp=userdelegationkey")
        #expect(AzureBlobRESTClient.iso(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
    }

    @Test("A link says when it really stops working, if the sign-in runs out first")
    func expiry() async throws {
        let soon = Date().addingTimeInterval(1800)
        let client = S3RESTClient(endpoint: S3Endpoint(region: "us-east-1"), credentialSource: ScriptedCloud.AWS(expiration: soon), session: ScriptedCloud.session)
        #expect(try await client.temporaryLink(bucket: "b-1", key: "k", expiresIn: 86400).expires == soon)
        let long = try await S3RESTClient(endpoint: S3Endpoint(region: "us-east-1"), credentialSource: ScriptedCloud.AWS()).temporaryLink(bucket: "b-1", key: "k", expiresIn: 1e9)
        #expect(long.url.absoluteString.contains("X-Amz-Expires=604800"))
    }
}

@Suite("Copying on the server")
struct ServerCopyTests {

    private func s3(_ name: String) -> S3Provider {
        S3Provider(profile: name, customHost: URL(string: "https://\(name).test")!, credentialSource: ScriptedCloud.AWS(), session: ScriptedCloud.session)
    }

    @Test("An S3 copy is pinned to the version it looked at, keeps its class, and won't replace")
    func s3Copy() async throws {
        ScriptedCloud.answer("copy1.test") {
            $0.httpMethod == "HEAD"
                ? .init(headers: ["Content-Length": "7", "ETag": "\"v1\"", "x-amz-storage-class": "STANDARD_IA"])
                : .init(body: "<CopyObjectResult><ETag>&quot;v1&quot;</ETag></CopyObjectResult>")
        }
        try await s3("copy1").copy(fromKey: "logs/a b+c.txt", in: StorageContainer(name: "from"), toKey: "new.txt", in: StorageContainer(name: "to"), replacesExisting: false, onProgress: nil)
        let put = try #require(ScriptedCloud.requests("copy1.test").last)
        #expect(put.httpMethod == "PUT" && put.url?.path == "/to/new.txt")
        #expect(put.value(forHTTPHeaderField: "x-amz-copy-source") == "/from/logs/a%20b%2Bc.txt")
        #expect(put.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == "\"v1\"")
        #expect(put.value(forHTTPHeaderField: "x-amz-storage-class") == "STANDARD_IA")
        #expect(put.value(forHTTPHeaderField: "If-None-Match") == "*")
    }

    @Test("S3's three ways of refusing a copy are told apart", arguments: [
        ("copy2", 412, "<Error><Code>PreconditionFailed</Code><Condition>If-None-Match</Condition></Error>", StorageProviderError.alreadyExists),
        ("copy3", 412, "<Error><Code>PreconditionFailed</Code><Condition>x-amz-copy-source-If-Match</Condition></Error>", .sourceChanged),
        // A 200 with the failure inside.
        ("copy4", 200, "<Error><Code>AccessDenied</Code></Error>", .dataPlaneForbidden(account: "to")),
    ])
    func s3Refusals(name: String, status: Int, body: String, expected: StorageProviderError) async throws {
        ScriptedCloud.answer("\(name).test") { $0.httpMethod == "HEAD" ? .init(headers: ["ETag": "\"\($0.url!.path)\""]) : .init(status: status, body: body) }
        await #expect(throws: expected) {
            try await s3(name).copy(fromKey: "a", in: StorageContainer(name: "from"), toKey: "b", in: StorageContainer(name: "to"), replacesExisting: false, onProgress: nil)
        }
    }

    @Test("A service that doesn't know the condition is asked first, and still never overwrites", arguments: [true, false])
    func unconditional(occupied: Bool) async throws {
        let name = "copy5\(occupied)".lowercased()
        ScriptedCloud.answer("\(name).test") { request in
            if request.httpMethod == "HEAD" { return .init(status: request.url!.path == "/to/b" && !occupied ? 404 : 200, headers: ["ETag": "\"\(request.url!.path)\""]) }
            return .init(status: request.value(forHTTPHeaderField: "If-None-Match") == nil ? 200 : 501, body: request.value(forHTTPHeaderField: "If-None-Match") == nil ? "" : "<Error><Code>NotImplemented</Code></Error>")
        }
        let copy = { try await s3(name).copy(fromKey: "a", in: StorageContainer(name: "from"), toKey: "b", in: StorageContainer(name: "to"), replacesExisting: false, onProgress: nil) }
        if occupied {
            await #expect(throws: StorageProviderError.alreadyExists) { try await copy() }
        } else {
            try await copy()
        }
        let written = ScriptedCloud.requests("\(name).test").contains { $0.httpMethod == "PUT" && $0.value(forHTTPHeaderField: "If-None-Match") == nil }
        #expect(written == !occupied)
    }

    @Test("An Azure copy waits until it's finished, and carries the tier and tags")
    func azure() async throws {
        let host = "copyacct.blob.core.windows.net"
        ScriptedCloud.answer(host) { request in
            switch (request.httpMethod, request.url!.path) {
            case ("HEAD", "/from/a"): .init(headers: ["Content-Length": "10", "ETag": "\"e1\"", "x-ms-access-tier": "Cool", "x-ms-tag-count": "1"])
            case ("GET", _): .init(body: "<Tags><TagSet><Tag><Key>team</Key><Value>a&amp;b</Value></Tag></TagSet></Tags>")
            case ("PUT", _): .init(status: 202, headers: ["x-ms-copy-id": "c1", "x-ms-copy-status": "pending"])
            default:
                ScriptedCloud.requests(host).filter { $0.httpMethod == "HEAD" }.count < 3
                    ? .init(headers: ["x-ms-copy-id": "c1", "x-ms-copy-status": "pending", "x-ms-copy-progress": "4/10"])
                    : .init(headers: ["x-ms-copy-id": "c1", "x-ms-copy-status": "success"])
            }
        }
        let client = AzureBlobRESTClient(endpoint: AzureStorageEndpoint(account: "copyacct"), tokenSource: ScriptedCloud.Entra(), session: ScriptedCloud.session)
        let progress = Progress4()
        try await client.copyBlob(fromContainer: "from", key: "a", toContainer: "to", key: "b", replacesExisting: false, pollEvery: .milliseconds(5)) { done, _ in progress.add(done) }
        #expect(progress.all == [4, 10])
        let put = try #require(ScriptedCloud.requests(host).first { $0.httpMethod == "PUT" })
        #expect(put.value(forHTTPHeaderField: "x-ms-copy-source") == "https://\(host)/from/a")
        #expect(put.value(forHTTPHeaderField: "x-ms-source-if-match") == "\"e1\"")
        #expect(put.value(forHTTPHeaderField: "x-ms-access-tier") == "Cool")
        #expect(put.value(forHTTPHeaderField: "x-ms-tags") == "team=a%26b")
        #expect(put.value(forHTTPHeaderField: "If-None-Match") == "*")
    }

    @Test("Azure saying the copy failed is a failure")
    func azureFailure() async throws {
        let host = "copyacct2.blob.core.windows.net"
        ScriptedCloud.answer(host) { $0.httpMethod == "PUT" ? .init(status: 202, headers: ["x-ms-copy-id": "c", "x-ms-copy-status": "failed"]) : .init() }
        let client = AzureBlobRESTClient(endpoint: AzureStorageEndpoint(account: "copyacct2"), tokenSource: ScriptedCloud.Entra(), session: ScriptedCloud.session)
        await #expect(throws: AzureBlobError.self) {
            try await client.copyBlob(fromContainer: "from", key: "a", toContainer: "to", key: "b", replacesExisting: true)
        }
    }

    @Test("A Data Lake account gets a real directory")
    func dataLakeFolder() async throws {
        let host = "lake.blob.core.windows.net"
        ScriptedCloud.answer(host) { $0.url!.absoluteString.hasSuffix("/") ? .init(status: 400, body: "<Error><Code>InvalidUri</Code></Error>") : .init(status: 201) }
        let provider = AzureBlobProvider(displayName: "lake", endpoint: AzureStorageEndpoint(account: "lake"), tokenSource: ScriptedCloud.Entra(), session: ScriptedCloud.session)
        try await provider.createFolder(key: "logs/new/", in: StorageContainer(name: "box"))
        let last = try #require(ScriptedCloud.requests(host).last)
        #expect(last.url?.absoluteString == "https://\(host)/box/logs/new")
        #expect(last.value(forHTTPHeaderField: "x-ms-meta-hdi_isfolder") == "true")
        #expect(last.value(forHTTPHeaderField: "If-None-Match") == "*")
    }

    @Test("The predicted event is the one a copy raises, and says which filters miss it")
    func events() {
        #expect(CopyPlan(byteCount: 1, target: .s3, isRelayed: false).predictedEvent.eventName == "s3:ObjectCreated:Copy")
        #expect(CopyPlan(byteCount: 6 << 30, target: .s3, isRelayed: false).predictedEvent.eventName == "s3:ObjectCreated:CompleteMultipartUpload")
        #expect(CopyPlan(byteCount: 1, target: .azureBlob(endpoint: .blob), isRelayed: false).predictedEvent.eventName == "CopyBlob")
        #expect(CopyPlan(byteCount: 1, target: .azureBlob(endpoint: .blob), isRelayed: true).predictedEvent.eventName == "PutBlob")
        #expect(!CopyPlan(byteCount: 1, target: .s3, isRelayed: false).predictedEvent.confidence.isReassuring)
    }
}

private final class Progress4: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    func add(_ value: Int64) { lock.withLock { values.append(value) } }
    var all: [Int64] { lock.withLock { values } }
}

@Suite("S3-compatible services")
struct S3ServiceTests {

    @Test("Addresses are read the way people type them", arguments: [
        ("localhost:9000", "http://localhost:9000"), ("192.168.1.4:9000/", "http://192.168.1.4:9000"),
        ("nas.local", "http://nas.local"), ("s3.example.com", "https://s3.example.com"),
        (" https://abc.r2.cloudflarestorage.com/ ", "https://abc.r2.cloudflarestorage.com"),
    ])
    func addresses(typed: String, expected: String) throws {
        #expect(try S3Service.endpoint(from: typed).absoluteString == expected)
    }

    @Test("Unencrypted addresses are only for this network")
    func insecure() {
        #expect(throws: S3Service.Problem.insecure) { try S3Service.endpoint(from: "http://s3.example.com") }
        #expect(throws: S3Service.Problem.insecure) { try S3Service.endpoint(from: "http://8.8.8.8:9000") }
        for bad in ["", "ftp://x.com", "https://key:secret@x.com", "https://x.com?a=b", "not an address"] {
            #expect(throws: S3Service.Problem.notAnAddress, "\(bad)") { try S3Service.endpoint(from: bad) }
        }
    }

    @Test("Services are remembered by name, and a forgotten one never reaches AWS")
    func store() throws {
        let suite = "strata-services-\(UUID().uuidString)"
        let store = S3ServiceStore(defaults: try #require(UserDefaults(suiteName: suite)))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let nas = S3Service(name: "NAS", endpoint: URL(string: "http://nas.local:9000")!, profile: "nas", region: "us-east-1")
        store.save(nas)
        store.save(S3Service(name: "Attic", endpoint: nas.endpoint, profile: "nas", region: "auto"))
        #expect(store.services.map(\.name) == ["Attic", "NAS"])
        store.remove(named: "Attic")
        #expect(store.services == [nas])
        let orphan = ProviderFactory.make(for: ProviderAccount(kind: .s3Compatible, name: "gone"))
        #expect(orphan.kind == .s3Compatible && orphan.displayName == "gone")
    }

    @Test("A profile's own endpoint is honoured")
    func profileEndpoint() {
        let profiles = AWSConfigFile.profiles(configContents: "[profile minio]\nendpoint_url = http://localhost:9000\nregion = us-east-1\n[profile aws]\n", credentialsContents: nil)
        #expect(profiles.map(\.endpointURL) == [nil, URL(string: "http://localhost:9000")])
        #expect(profiles.last?.summary == "localhost \u{00B7} us-east-1")
    }
}

/// The same operations against a server that really stores and copies things. It doesn't
/// check signatures; the reference vectors above are what cover those. Skipped unless one is running:
///
/// ```
/// uvx --from 'moto[server]' moto_server -p 5599
/// TEST_RUNNER_STRATA_S3_ENDPOINT=http://localhost:5599 xcodebuild … test
/// ```
@Suite("Against a local S3 server", .enabled(if: ProcessInfo.processInfo.environment["STRATA_S3_ENDPOINT"] != nil))
struct LocalS3Tests {
    let endpoint = URL(string: ProcessInfo.processInfo.environment["STRATA_S3_ENDPOINT"] ?? "http://localhost")!
    let bucket = StorageContainer(name: "t-\(UUID().uuidString.lowercased())")

    private func makeProvider() async throws -> (S3Provider, S3RESTClient) {
        let client = S3RESTClient(endpoint: S3Endpoint(region: "us-east-1", customHost: endpoint), credentialSource: ScriptedCloud.AWS())
        try await client.perform(method: "PUT", url: endpoint.appendingPathComponent(bucket.name), payload: .empty)
        return (S3Provider(profile: "p", customHost: endpoint, serviceName: "local", credentialSource: ScriptedCloud.AWS()), client)
    }
    private func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("strata-local-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    @Test("Folders, copies, and links work for real")
    func everything() async throws {
        let (provider, client) = try await makeProvider()
        #expect(try await provider.listContainers().contains { $0.name == bucket.name })

        try await provider.createFolder(key: "new folder/", in: bucket)
        await #expect(throws: StorageProviderError.alreadyExists) { try await provider.createFolder(key: "new folder/", in: bucket) }
        #expect(try await provider.listObjects(in: bucket, prefix: "").map(\.key) == ["new folder/"])
        #expect(try await provider.listObjects(in: bucket, prefix: "new folder/").isEmpty)

        let text = Data("hello".utf8)
        try await client.perform(method: "PUT", url: client.endpoint.objectURL(bucket: bucket.name, key: "a b+\u{E9}.txt")!, payload: .data(text), body: .data(text), extraHeaders: ["Content-Type": "text/x-test", "x-amz-meta-owner": "me", "x-amz-storage-class": "STANDARD_IA", "x-amz-tagging": "k=v%20w"])
        try await provider.copy(fromKey: "a b+\u{E9}.txt", in: bucket, toKey: "new folder/c.txt", in: bucket, replacesExisting: false, onProgress: nil)
        let copied = try await client.copySource(bucket: bucket.name, key: "new folder/c.txt")
        #expect(copied.size == 5 && copied.storageClass == "STANDARD_IA")
        #expect(copied.carriedHeaders["Content-Type"] == "text/x-test" && copied.carriedHeaders["x-amz-meta-owner"] == "me")
        #expect(try await client.objectTags(bucket: bucket.name, key: "new folder/c.txt").map(\.value) == ["v w"])

        let link = try await provider.temporaryLink(forKey: "a b+\u{E9}.txt", in: bucket, expiresIn: 60)
        let (body, response) = try await URLSession.shared.data(from: link.url)
        #expect((response as? HTTPURLResponse)?.statusCode == 200 && body == text)
        await #expect(throws: (any Error).self) { try await provider.temporaryLink(forKey: "missing", in: bucket, expiresIn: 60) }
    }

    @Test("A copy too big for one request is put together from parts, with everything it had")
    func parts() async throws {
        let (_, client) = try await makeProvider()
        var bytes = Data(count: 11 * 1024 * 1024)
        for index in stride(from: 0, to: bytes.count, by: 997) { bytes[index] = UInt8(truncatingIfNeeded: index) }
        try await client.perform(method: "PUT", url: client.endpoint.objectURL(bucket: bucket.name, key: "big")!, payload: .unsigned, body: .data(bytes), extraHeaders: ["Cache-Control": "no-store", "x-amz-meta-owner": "me", "x-amz-tagging": "k=v"])
        var source = try await client.copySource(bucket: bucket.name, key: "big")
        source.tagCount = 1
        let progress = Progress4()
        try await client.copyObject(from: source, toBucket: bucket.name, key: "big2", replacesExisting: false, singleRequestLimit: 1, partSize: 5 << 20, readTags: { try await client.objectTags(bucket: bucket.name, key: "big") }) { done, _ in progress.add(done) }
        #expect(progress.all.count == 3 && progress.all.last == Int64(bytes.count))
        let copied = try await client.copySource(bucket: bucket.name, key: "big2")
        #expect(copied.etag?.hasSuffix("-3\"") == true)
        #expect(copied.carriedHeaders["Cache-Control"] == "no-store" && copied.carriedHeaders["x-amz-meta-owner"] == "me")
        #expect(try await client.objectTags(bucket: bucket.name, key: "big2").count == 1)
        let there = try file(Data())
        try await client.downloadObject(bucket: bucket.name, key: "big2", to: there)
        #expect(try Data(contentsOf: there) == bytes)
    }
}
