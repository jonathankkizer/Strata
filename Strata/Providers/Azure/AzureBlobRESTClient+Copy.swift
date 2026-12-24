import CryptoKit
import Foundation

/// Copying inside an account, where the bytes never leave Azure, folders, and links that
/// carry their own permission.
extension AzureBlobRESTClient {

    // MARK: - Folders

    /// An empty blob whose name ends in a slash. A Data Lake account has real directories
    /// and won't take such a name; there an empty blob marked as a folder makes one.
    func createFolder(container: String, key: String) async throws {
        let headers = [
            "x-ms-blob-type": "BlockBlob",
            "Content-Type": "application/x-directory",
            "If-None-Match": "*",
        ]
        do {
            try await perform(method: "PUT", url: endpoint.url(container: container, key: key), body: .data(Data()), extraHeaders: headers)
        } catch AzureBlobError.httpError(400, .some("InvalidUri"), _) where key.hasSuffix("/") && key.count > 1 {
            try await perform(
                method: "PUT", url: endpoint.url(container: container, key: String(key.dropLast())), body: .data(Data()),
                extraHeaders: headers.merging(["x-ms-meta-hdi_isfolder": "true"]) { $1 }
            )
        }
    }

    // MARK: - Copy Blob

    /// Copies a blob within the account, waiting until Azure says it's done. `Copy Blob`
    /// is accepted first and carried out after; inside one account that's usually at once.
    func copyBlob(
        fromContainer sourceContainer: String,
        key sourceKey: String,
        toContainer container: String,
        key: String,
        replacesExisting: Bool,
        pollEvery interval: Duration = .milliseconds(500),
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let sourceURL = endpoint.url(container: sourceContainer, key: sourceKey)
        let url = endpoint.url(container: container, key: key)
        let source = try await perform(method: "HEAD", url: sourceURL, body: nil, extraHeaders: [:]).response
        let size = source.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? 0

        var headers = ["x-ms-copy-source": try await credential.copySource(sourceURL)]
        // Pinned to the version just looked at, or a copy could be of a later one.
        headers["x-ms-source-if-match"] = source.value(forHTTPHeaderField: "ETag")
        if !replacesExisting { headers["If-None-Match"] = "*" }
        // Metadata comes along by itself. A tier somebody chose, and tags, don't.
        if let tier = source.value(forHTTPHeaderField: "x-ms-access-tier"), ["Hot", "Cool", "Cold"].contains(tier),
           source.value(forHTTPHeaderField: "x-ms-access-tier-inferred")?.lowercased() != "true" {
            headers["x-ms-access-tier"] = tier
        }
        if let count = source.value(forHTTPHeaderField: "x-ms-tag-count").flatMap(Int.init), count > 0 {
            let tags = try await perform(method: "GET", url: endpoint.url(container: sourceContainer, key: sourceKey, query: [(name: "comp", value: "tags")]), body: nil, extraHeaders: [:]).data
            headers["x-ms-tags"] = StrictPercentEncoding.query(try TagSetXMLParser().parse(tags))
        }

        let accepted = try await perform(method: "PUT", url: url, body: .data(Data()), extraHeaders: headers).response
        let copyID = accepted.value(forHTTPHeaderField: "x-ms-copy-id")
        var status = accepted.value(forHTTPHeaderField: "x-ms-copy-status")
        do {
            while status == "pending" {
                try await Task.sleep(for: interval)
                let now = try await perform(method: "HEAD", url: url, body: nil, extraHeaders: [:]).response
                // Somebody else wrote here since; what's there isn't this copy.
                guard now.value(forHTTPHeaderField: "x-ms-copy-id") == copyID else { throw StorageProviderError.sourceChanged }
                status = now.value(forHTTPHeaderField: "x-ms-copy-status")
                if let done = now.value(forHTTPHeaderField: "x-ms-copy-progress")?.split(separator: "/").first.flatMap({ Int64($0) }) {
                    onProgress?(done, size)
                }
            }
        } catch {
            if let copyID, error is CancellationError || (error as? URLError)?.code == .cancelled {
                await abandonCopy(copyID, container: container, key: key)
            }
            throw error
        }
        guard status == "success" else {
            throw AzureBlobError.httpError(status: accepted.statusCode, code: "CopyFailed", message: status ?? "")
        }
        onProgress?(size, size)
    }

    /// Stops a copy that's under way and removes the empty blob an aborted one leaves.
    /// Unstructured, as a cancelled task can't send anything.
    private func abandonCopy(_ copyID: String, container: String, key: String) async {
        await Task {
            let url = endpoint.url(container: container, key: key, query: [(name: "comp", value: "copy"), (name: "copyid", value: copyID)])
            // Refused if it finished first, and then the copy is whole and stays.
            guard (try? await perform(method: "PUT", url: url, body: .data(Data()), extraHeaders: ["x-ms-copy-action": "abort"])) != nil else { return }
            try? await deleteBlob(container: container, key: key)
        }.value
    }

    // MARK: - Links

    /// A key Azure hands out for signing links with this sign-in's own permission, so no
    /// account key is ever involved.
    struct DelegationKey: Sendable, Equatable {
        var objectID, tenantID, start, expiry, service, version, value: String

        init?(xml: String) {
            func field(_ name: String) -> String? { S3ErrorXMLParser.element(name, in: xml) }
            guard let objectID = field("SignedOid"), let tenantID = field("SignedTid"),
                  let start = field("SignedStart"), let expiry = field("SignedExpiry"),
                  let service = field("SignedService"), let version = field("SignedVersion"),
                  let value = field("Value") else { return nil }
            (self.objectID, self.tenantID, self.start, self.expiry) = (objectID, tenantID, start, expiry)
            (self.service, self.version, self.value) = (service, version, value)
        }
    }

    /// The longest a delegation key, and so a link signed with one, can last.
    static let longestLink: TimeInterval = 7 * 24 * 60 * 60

    func temporaryLink(container: String, key: String, expiresIn: TimeInterval, now: Date = Date()) async throws -> TemporaryLink {
        // Started a little in the past, for clocks that disagree; the whole span has to
        // fit in seven days.
        let start = now.addingTimeInterval(-5 * 60)
        let expires = min(now.addingTimeInterval(expiresIn), start.addingTimeInterval(Self.longestLink))
        if let saved = credential as? AzureSavedKey {
            guard case .azureKey(let accountKey) = try await saved.secret.value() else { throw SavedKeyError.cannotMakeLinks(saved.secret.account) }
            let query = Self.signedLinkQuery(account: endpoint.account, container: container, key: key, accountKey: accountKey, start: Self.iso(start), expiry: Self.iso(expires))
            return TemporaryLink(url: endpoint.url(container: container, key: key, query: query), expires: expires)
        }
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><KeyInfo><Start>\(Self.iso(start))</Start><Expiry>\(Self.iso(expires))</Expiry></KeyInfo>"
        let data = try await perform(
            method: "POST",
            url: endpoint.url(query: [(name: "restype", value: "service"), (name: "comp", value: "userdelegationkey")]),
            body: .data(Data(body.utf8)), extraHeaders: ["Content-Type": "application/xml"]
        ).data
        guard let delegation = DelegationKey(xml: String(data: data, encoding: .utf8) ?? "") else { throw AzureBlobError.malformedResponse }
        let query = Self.signedLinkQuery(account: endpoint.account, container: container, key: key, delegation: delegation, start: Self.iso(start), expiry: Self.iso(expires))
        return TemporaryLink(url: endpoint.url(container: container, key: key, query: query), expires: expires)
    }

    static func iso(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon).timeZone(separator: .omitted))
    }

    /// The layout Azure signs changes between versions, so the link names the one this is
    /// written for rather than whatever `apiVersion` moves on to.
    static let linkVersion = "2021-12-02"

    /// The same link signed with the account key itself.
    static func signedLinkQuery(account: String, container: String, key: String, accountKey: String, start: String, expiry: String) -> [(name: String, value: String)] {
        let fields = [
            "r", start, expiry, "/blob/\(account)/\(container)/\(key)",
            "", "", "https", linkVersion, "b",
            "", "",                 // snapshot, encryption scope
            "", "", "", "", "",     // response header overrides
        ]
        return [
            ("st", start), ("se", expiry), ("sp", "r"), ("spr", "https"), ("sv", linkVersion), ("sr", "b"),
            ("sig", AzureSavedKey.signature(fields.joined(separator: "\n"), key: accountKey)),
        ]
    }

    /// Read-only, https-only, for one blob.
    static func signedLinkQuery(account: String, container: String, key: String, delegation: DelegationKey, start: String, expiry: String) -> [(name: String, value: String)] {
        let fields = [
            "r", start, expiry, "/blob/\(account)/\(container)/\(key)",
            delegation.objectID, delegation.tenantID, delegation.start, delegation.expiry, delegation.service, delegation.version,
            "", "", "",             // authorised user, unauthorised user, correlation ID
            "", "https", linkVersion, "b",
            "", "",                 // snapshot, encryption scope
            "", "", "", "", "",     // response header overrides
        ]
        let secret = SymmetricKey(data: Data(base64Encoded: delegation.value) ?? Data())
        let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(fields.joined(separator: "\n").utf8), using: secret)).base64EncodedString()
        return [
            ("st", start), ("se", expiry), ("sp", "r"), ("spr", "https"), ("sv", linkVersion), ("sr", "b"),
            ("skoid", delegation.objectID), ("sktid", delegation.tenantID), ("skt", delegation.start), ("ske", delegation.expiry),
            ("sks", delegation.service), ("skv", delegation.version), ("sig", signature),
        ]
    }
}
