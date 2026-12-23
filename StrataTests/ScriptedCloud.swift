import Foundation
@testable import Strata

/// A pretend service: each test names a host nobody else uses and says how it answers.
final class ScriptedCloud: URLProtocol {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = ""
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [String: @Sendable (URLRequest) -> Reply] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    static func answer(_ host: String, _ script: @escaping @Sendable (URLRequest) -> Reply) {
        lock.withLock { scripts[host] = script }
    }
    static func requests(_ host: String) -> [URLRequest] { lock.withLock { log[host] ?? [] } }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedCloud.self]
        return URLSession(configuration: configuration)
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let host = request.url?.host ?? ""
        let script = Self.lock.withLock {
            Self.log[host, default: []].append(request)
            return Self.scripts[host]
        }
        let reply = script?(request) ?? Reply(status: 404)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    struct AWS: AWSCredentialSource {
        var expiration: Date?
        func credentials(asOf now: Date) async throws -> AWSCredentials {
            AWSCredentials(accessKeyID: "AKID", secretAccessKey: "SECRET", sessionToken: nil, expiration: expiration)
        }
    }
    struct Entra: AzureTokenSource {
        func token(asOf now: Date) async throws -> AzureAccessToken {
            AzureAccessToken(accessToken: "t", expiresOn: .distantFuture)
        }
    }
}
