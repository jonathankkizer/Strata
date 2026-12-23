import Testing
import Foundation
import Network
@testable import Strata

@Suite("Credentials stay off disk")
struct PrivateSessionTests {
    @Test("Requests that carry credentials have nowhere to be cached")
    func noCache() {
        #expect(URLSession.strataPrivate.configuration.urlCache == nil)
        #expect(URLSession.strataPrivate.configuration.httpCookieStorage == nil)
    }

    @Test("The old cache is removed and nothing else")
    func removesLegacy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("strata-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Cache.db", "Cache.db-wal", "Previews"] { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
        LegacyResponseCache.remove(from: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Previews"])
    }
}

/// Against a real server on this Mac, since URLProtocol stubs can't resume a download.
@Suite("Resuming downloads", .serialized)
struct DownloadResumeTests {

    /// Serves half of version A and drops the connection; every later request gets the
    /// requested range of `later`, ignoring `If-Range` as a service may.
    private func run(laterTag: String, laterByte: UInt8) async throws -> Result<Data, any Error> {
        let server = try HalfwayServer(laterTag: laterTag, laterByte: laterByte)
        defer { server.stop() }
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(try await server.port())/object")!)
        let state = DownloadResumeState()
        await #expect(throws: URLError.self) {
            _ = try await DownloadSession.shared.download(request, resume: state)
        }
        #expect(state.resumeData != nil)
        do {
            let (file, http) = try await DownloadSession.shared.download(request, resume: state)
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(http.statusCode == 206)
            return .success(try Data(contentsOf: file))
        } catch {
            return .failure(error)
        }
    }

    @Test("An object replaced part-way isn't joined onto the old one")
    func replaced() async throws {
        let result = try await run(laterTag: "\"B\"", laterByte: 66)
        #expect(throws: DownloadResumeRejected.self) { _ = try result.get() }
    }

    @Test("Stopping waits for the resume data, so a quick Retry can use it")
    func stopThenRetry() async throws {
        let server = try HalfwayServer(laterTag: "\"A\"", laterByte: 65, stalls: true)
        defer { server.stop() }
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(try await server.port())/object")!)
        let state = DownloadResumeState()
        let arrived = ProgressRecorder()
        let first = Task { try await DownloadSession.shared.download(request, resume: state) { sent, _ in arrived.record(sent) } }
        for _ in 0..<6000 where (arrived.last ?? 0) < 1_000_000 { try await Task.sleep(for: .milliseconds(10)) }
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }
        #expect(state.resumeData != nil)
    }

    @Test("The same object carries on where it stopped")
    func unchanged() async throws {
        let data = try await run(laterTag: "\"A\"", laterByte: 65).get()
        #expect(data.count == HalfwayServer.size)
        #expect(data.allSatisfy { $0 == 65 })
    }
}

@Suite("Uploading symlinks")
struct SymlinkSizeTests {
    @Test("A link is sized by the file it leads to, and named as itself")
    func sizes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("strata-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("real.bin"), link = folder.appendingPathComponent("latest.bin")
        try Data(repeating: 1, count: 5000).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("sublink"), withDestinationURL: folder.appendingPathComponent("sub"))

        #expect(FileFingerprint(link)?.size == 5000)
        let loose = UploadPlanning.expand(urls: [link], prefix: "", target: .s3)
        #expect(loose.map(\.key) == ["latest.bin"])
        #expect(loose.first?.plan.byteCount == 5000)
        let tree = UploadPlanning.expand(urls: [folder], prefix: "", target: .s3)
        #expect(tree.map(\.key) == ["\(folder.lastPathComponent)/latest.bin", "\(folder.lastPathComponent)/real.bin"])
        #expect(tree.allSatisfy { $0.plan.byteCount == 5000 })
    }
}

@Suite("S3 regions from config")
struct RegionTests {
    @Test("A region that can't be a hostname doesn't crash")
    func badRegion() {
        #expect(S3Endpoint(region: "us-east-1 # prod").serviceURL.host == "s3.amazonaws.com")
        #expect(S3Endpoint(region: "eu-west-1").serviceURL.host == "s3.eu-west-1.amazonaws.com")
    }
}

/// Sends half of version A and drops the connection, then the requested range of `later`.
/// With `stalls`, the first connection stays open instead of dropping.
private final class HalfwayServer: @unchecked Sendable {
    static let size = 4_000_000
    private let listener: NWListener
    private let queue = DispatchQueue(label: "halfway-server")
    private let laterTag: String
    private let laterByte: UInt8
    private let stalls: Bool

    init(laterTag: String, laterByte: UInt8, stalls: Bool = false) throws {
        self.stalls = stalls
        self.laterTag = laterTag
        self.laterByte = laterByte
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.serve($0) }
        listener.start(queue: queue)
    }

    func port() async throws -> UInt16 {
        for _ in 0..<6000 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.cannotConnectToHost)
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
            let text = String(decoding: data ?? Data(), as: UTF8.self)
            let range = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("range: bytes=") }
            let offset = range.flatMap { Int($0.split(separator: "=")[1].split(separator: "-")[0]) }
            var reply: Data
            if let offset {
                reply = Data("HTTP/1.1 206 Partial Content\r\nETag: \(laterTag)\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(offset)-\(Self.size - 1)/\(Self.size)\r\nContent-Length: \(Self.size - offset)\r\nConnection: close\r\n\r\n".utf8)
                reply.append(Data(repeating: laterByte, count: Self.size - offset))
            } else {
                reply = Data("HTTP/1.1 200 OK\r\nETag: \"A\"\r\nAccept-Ranges: bytes\r\nContent-Length: \(Self.size)\r\nConnection: close\r\n\r\n".utf8)
                reply.append(Data(repeating: 65, count: Self.size / 2))
            }
            connection.send(content: reply, completion: .contentProcessed { [queue, stalls] _ in
                if stalls, offset == nil { return }
                queue.asyncAfter(deadline: .now() + 0.5) { connection.cancel() }
            })
        }
    }
}
