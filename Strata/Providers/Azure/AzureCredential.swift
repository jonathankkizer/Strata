import CryptoKit
import Foundation

/// How a request to Azure shows it's allowed.
protocol AzureCredential: Sendable {
    /// The last thing done to a request: a signature covers everything else about it.
    func authorize(_ request: URLRequest, contentLength: Int64) async throws -> URLRequest
    /// A source for Azure to copy from, on this account's say-so.
    func copySource(_ url: URL) async throws -> String
    func invalidate(issuedBefore date: Date) async
    /// The same failure in terms of what was used.
    func explain(_ error: any Error) async -> any Error
}

/// Signed in: a token on each request.
struct AzureBearer: AzureCredential {
    let source: any AzureTokenSource

    func authorize(_ request: URLRequest, contentLength: Int64) async throws -> URLRequest {
        var request = request
        request.setValue("Bearer \(try await source.token(asOf: Date()).accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }
    func copySource(_ url: URL) -> String { url.absoluteString }
    func invalidate(issuedBefore date: Date) async { await source.invalidate(issuedBefore: date) }
    func explain(_ error: any Error) -> any Error { error }
}

/// With an account key, which signs each request, or a shared access signature, which goes
/// on the end of each address.
struct AzureSavedKey: AzureCredential {
    let account: String
    let secret: SavedSecret

    func authorize(_ request: URLRequest, contentLength: Int64) async throws -> URLRequest {
        switch try await secret.value() {
        case .azureKey(let key):
            return Self.sign(request, account: account, key: key, contentLength: contentLength, date: Date())
        case .azureSAS(let signature):
            var request = request
            request.url = request.url.map { Self.adding(signature, to: $0) }
            return request
        case .awsKeys:
            throw SavedKeyError.refused(secret.account)
        }
    }

    func copySource(_ url: URL) async throws -> String {
        guard case .azureSAS(let signature) = try await secret.value() else { return url.absoluteString }
        return Self.adding(signature, to: url).absoluteString
    }

    func invalidate(issuedBefore date: Date) async { await secret.forget(readBefore: date) }

    func explain(_ error: any Error) async -> any Error {
        switch error {
        case StorageProviderError.unauthorized, StorageProviderError.dataPlaneForbidden, StorageProviderError.networkRestricted:
            // Whatever reason was given, this one's enough.
            if case .azureSAS(let signature)? = try? await secret.value(),
               let end = URLComponents(string: "?" + signature)?.queryItems?.first(where: { $0.name == "se" })?.value.flatMap(AzureKeyText.date), end < Date() {
                return SavedKeyError.expired(secret.account, end)
            }
        default:
            break
        }
        switch error {
        case StorageProviderError.unauthorized:
            return SavedKeyError.refused(secret.account)
        case StorageProviderError.dataPlaneForbidden:
            return SavedKeyError.notAllowed(secret.account)
        default:
            return error
        }
    }

    static func adding(_ signature: String, to url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.percentEncodedQuery = [components.percentEncodedQuery, signature].compactMap { $0 }.joined(separator: "&")
        return components.url ?? url
    }

    // MARK: - Shared Key

    static func signature(_ text: String, key: String) -> String {
        let key = SymmetricKey(data: Data(base64Encoded: key) ?? Data())
        return Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)).base64EncodedString()
    }

    static func sign(_ request: URLRequest, account: String, key: String, contentLength: Int64, date: Date) -> URLRequest {
        var request = request
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        request.setValue(formatter.string(from: date), forHTTPHeaderField: "x-ms-date")
        // Left out, URLSession may put in one of its own after the signing. This is what
        // Azure takes a missing one to mean.
        if ["PUT", "POST"].contains(request.httpMethod), request.value(forHTTPHeaderField: "Content-Type") == nil {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let signature = signature(stringToSign(request, account: account, contentLength: contentLength), key: key)
        request.setValue("SharedKey \(account):\(signature)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func stringToSign(_ request: URLRequest, account: String, contentLength: Int64) -> String {
        func header(_ name: String) -> String { request.value(forHTTPHeaderField: name) ?? "" }
        let standard = [
            request.httpMethod ?? "GET", header("Content-Encoding"), header("Content-Language"),
            contentLength == 0 ? "" : "\(contentLength)", header("Content-MD5"), header("Content-Type"),
            "",     // Date, given as x-ms-date
            header("If-Modified-Since"), header("If-Match"), header("If-None-Match"), header("If-Unmodified-Since"), header("Range"),
        ]
        let own = (request.allHTTPHeaderFields ?? [:])
            .map { (name: $0.key.lowercased(), value: $0.value.trimmingCharacters(in: .whitespaces)) }
            .filter { $0.name.hasPrefix("x-ms-") }.sorted { $0.name < $1.name }.map { "\($0.name):\($0.value)" }
        let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let path = components?.percentEncodedPath ?? ""
        let parameters = Dictionary(grouping: components?.queryItems ?? []) { $0.name.lowercased() }
            .mapValues { $0.compactMap(\.value).sorted().joined(separator: ",") }
            .sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        return (standard + own + ["/\(account)\(path.isEmpty ? "/" : path)"] + parameters).joined(separator: "\n")
    }
}

/// Access keys for S3, or something like it, out of the Keychain.
struct SavedAWSKeys: AWSCredentialSource {
    let secret: SavedSecret

    func credentials(asOf now: Date) async throws -> AWSCredentials {
        guard case .awsKeys(let id, let key) = try await secret.value() else { throw SavedKeyError.missing(secret.account) }
        return AWSCredentials(accessKeyID: id, secretAccessKey: key, sessionToken: nil, expiration: nil)
    }
    func invalidate(issuedBefore date: Date) async { await secret.forget(readBefore: date) }
    func explain(_ error: any Error) -> any Error {
        switch error {
        case StorageProviderError.unauthorized: SavedKeyError.refused(secret.account)
        case StorageProviderError.dataPlaneForbidden: SavedKeyError.notAllowed(secret.account)
        default: error
        }
    }
}
