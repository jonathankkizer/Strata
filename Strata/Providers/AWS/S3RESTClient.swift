import CryptoKit
import Foundation

enum S3Error: Error, Sendable {
    case notHTTPResponse
    case malformedResponse
    case httpError(status: Int, code: String?, message: String?)
    /// The bucket lives in another region. Carries the right one when S3 tells us,
    /// so the caller can retry rather than just fail.
    case wrongRegion(bucket: String, correctRegion: String?)
    case noSuchBucket(String)
}

/// The S3 data-plane operations Strata needs, over SigV4-signed REST.
///
/// Deliberately the same shape as `AzureBlobRESTClient`: a `perform` that signs,
/// sends, and maps status codes; XML parsing via Foundation; downloads through the
/// shared `DownloadSession` so byte progress works; uploads streamed from disk so
/// memory stays bounded regardless of object size.
struct S3RESTClient: Sendable {

    let endpoint: S3Endpoint
    let credentialSource: any AWSCredentialSource
    let session: URLSession
    let downloader: DownloadSession
    let retryPolicy: RetryPolicy
    /// How many parts of one upload go out at a time.
    let partParallelism: Int

    var signer: SigV4Signer { SigV4Signer(region: endpoint.region, service: "s3") }

    init(
        endpoint: S3Endpoint,
        credentialSource: any AWSCredentialSource,
        session: URLSession = .strataPrivate,
        downloader: DownloadSession = .shared,
        retryPolicy: RetryPolicy = .standard,
        partParallelism: Int = ChunkedUpload.defaultParallelism
    ) {
        self.partParallelism = partParallelism
        self.endpoint = endpoint
        self.credentialSource = credentialSource
        self.session = session
        self.downloader = downloader
        self.retryPolicy = retryPolicy
    }

    // MARK: - Reads

    func listBuckets() async throws -> [StorageContainer] {
        let data = try await perform(method: "GET", url: endpoint.serviceURL, payload: .empty).data
        return try S3BucketListXMLParser().parse(data)
    }

    /// One page of a listing. `delimiter` of "/" produces `CommonPrefixes`, which is
    /// what makes S3's flat keyspace browsable as folders.
    func listObjectsPage(
        bucket: String,
        prefix: String,
        delimiter: String? = "/",
        continuationToken: String? = nil,
        maxKeys: Int = 1000
    ) async throws -> S3ObjectPage {
        guard var components = URLComponents(url: endpoint.bucketURL(bucket), resolvingAgainstBaseURL: false) else {
            throw S3Error.malformedResponse
        }
        var query: [(name: String, value: String)] = [
            ("list-type", "2"),
            ("max-keys", String(maxKeys)),
            // Keys come back percent-encoded, so ones XML can't carry faithfully
            // (leading or trailing spaces, control characters) survive the trip.
            ("encoding-type", "url"),
        ]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let delimiter { query.append(("delimiter", delimiter)) }
        if let continuationToken {
            query.append(("continuation-token", continuationToken))
        }
        // `percentEncodedQuery` with our own encoder, never `queryItems` — see
        // `SigV4Signer.canonicalQueryString`. URLComponents' encoding is too permissive
        // for SigV4 and every listing would 403.
        components.percentEncodedQuery = SigV4Signer.canonicalQueryString(query)
        guard let url = components.url else { throw S3Error.malformedResponse }

        let data = try await perform(method: "GET", url: url, payload: .empty, bucket: bucket).data
        return try S3ObjectListXMLParser(isURLEncoded: true, keepsFolderMarkers: delimiter == nil).parse(data)
    }

    /// Every page of a listing. S3 caps a response at 1000 keys, so a folder with more
    /// than that would silently appear truncated without this.
    ///
    /// `maxKeys` is exposed mainly so tests can force real paging against a handful of
    /// objects rather than having to create a thousand.
    func listAllObjects(
        bucket: String,
        prefix: String,
        delimiter: String? = "/",
        maxKeys: Int = 1000,
        onPage: (@Sendable ([StorageObject]) async -> Void)? = nil
    ) async throws -> [StorageObject] {
        var all: [StorageObject] = []
        var token: String?
        repeat {
            let previous = token
            let page = try await listObjectsPage(
                bucket: bucket,
                prefix: prefix,
                delimiter: delimiter,
                continuationToken: token,
                maxKeys: maxKeys
            )
            // Handed over or collected, not both: a second copy of a huge folder is
            // memory nobody reads.
            if let onPage { await onPage(page.objects) } else { all.append(contentsOf: page.objects) }
            token = page.isTruncated ? page.continuationToken : nil
            // Neither can be followed, and the second would spin forever. An error, not
            // an early end: a folder delete works from this list.
            if page.isTruncated, token == nil || token == previous {
                throw StorageProviderError.incompleteListing
            }
        } while token != nil
        return all
    }

    func headObject(bucket: String, key: String) async throws -> ObjectMetadata {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else {
            throw S3Error.malformedResponse
        }
        let response = try await perform(method: "HEAD", url: url, payload: .empty, bucket: bucket).response
        return Self.metadata(from: response)
    }

    /// Streams an object to disk with byte progress. Uses `DownloadSession` for the
    /// same reason Azure does — the async convenience API never calls the download
    /// delegate, so progress would be invisible.
    func downloadObject(
        bucket: String,
        key: String,
        to destinationURL: URL,
        resume: DownloadResumeState? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let attempt = {
            try await retryingOnceIfRejected {
                try await retryPolicy.run {
                    try await downloadObjectOnce(bucket: bucket, key: key, to: destinationURL, resume: resume, onProgress: onProgress)
                }
            }
        }
        do {
            try await attempt()
        } catch is DownloadResumeRejected {
            // The resume data was spent on the refused attempt; this one starts fresh.
            try await attempt()
        }
    }

    private func downloadObjectOnce(
        bucket: String,
        key: String,
        to destinationURL: URL,
        resume: DownloadResumeState?,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else {
            throw S3Error.malformedResponse
        }
        let request = try await signedRequest(method: "GET", url: url, payload: .empty)
        let resumed = resume?.resumeData != nil
        let (temporaryURL, http) = try await downloader.download(request, resume: resume, onProgress: onProgress)

        var consumed = false
        defer { if !consumed { try? FileManager.default.removeItem(at: temporaryURL) } }

        guard (200..<300).contains(http.statusCode) else {
            // A resumed request replays the original's signature, which S3 only
            // honours for about fifteen minutes.
            if resumed, !RetryPolicy.isTransient(status: http.statusCode) { throw DownloadResumeRejected() }
            // A failed GET still writes S3's error XML to the temp file.
            let body = (try? String(contentsOf: temporaryURL, encoding: .utf8)) ?? ""
            throw Self.failure(
                status: http.statusCode,
                body: body,
                bucket: bucket,
                response: http,
                signedRegion: endpoint.region
            )
        }

        let manager = FileManager.default
        if manager.fileExists(atPath: destinationURL.path) {
            _ = try manager.replaceItemAt(destinationURL, withItemAt: temporaryURL)
        } else {
            try manager.moveItem(at: temporaryURL, to: destinationURL)
        }
        consumed = true
    }

    /// The region a bucket actually lives in. S3 returns an empty
    /// `LocationConstraint` for us-east-1 and, confusingly, `EU` for eu-west-1.
    func bucketRegion(bucket: String) async throws -> String {
        // This one call has to go to the global endpoint, path-style, as the AWS CLI does:
        // a regional one refuses to say where another region's bucket is.
        guard endpoint.isGlobalLookupAvailable else { return endpoint.region }
        let global = S3RESTClient(
            endpoint: S3Endpoint(region: "us-east-1", addressing: .path), credentialSource: credentialSource,
            session: session, downloader: downloader, retryPolicy: retryPolicy
        )
        guard var components = URLComponents(url: global.endpoint.bucketURL(bucket), resolvingAgainstBaseURL: false) else {
            throw S3Error.malformedResponse
        }
        components.percentEncodedQuery = "location="
        guard let url = components.url else { throw S3Error.malformedResponse }

        let (data, response) = try await global.perform(method: "GET", url: url, payload: .empty, bucket: bucket)
        if let header = response.value(forHTTPHeaderField: "x-amz-bucket-region"), !header.isEmpty {
            return header
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        guard let constraint = S3ErrorXMLParser.element("LocationConstraint", in: body) else {
            return "us-east-1"
        }
        return constraint == "EU" ? "eu-west-1" : constraint
    }

    /// Removes an object. S3 answers 204 whether or not the key existed, so this is
    /// idempotent by nature — which is what makes it safe for test teardown.
    func deleteObject(bucket: String, key: String) async throws {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else {
            throw S3Error.malformedResponse
        }
        _ = try await perform(method: "DELETE", url: url, payload: .empty, bucket: bucket)
    }

    /// The most keys S3 takes in one DeleteObjects request is a thousand. Fewer keeps
    /// the progress bar moving.
    static let deletionBatchSize = 250

    /// Removes many objects in one request, returning only the ones that failed.
    ///
    /// A key with a control character can't be written in XML 1.0 at all, so those (and
    /// everything, on a service that doesn't have this request) go one at a time.
    func deleteObjects(bucket: String, keys: [String]) async throws -> [String: any Error] {
        let listable = keys.filter(Self.isRepresentableInXML)
        var failures: [String: any Error] = [:]
        var oneByOne = keys.filter { !Self.isRepresentableInXML($0) }

        if listable.count == 1 {
            oneByOne += listable
        } else if !listable.isEmpty {
            guard var components = URLComponents(url: endpoint.bucketURL(bucket), resolvingAgainstBaseURL: false) else {
                throw S3Error.malformedResponse
            }
            if components.percentEncodedPath.isEmpty { components.percentEncodedPath = "/" }
            components.percentEncodedQuery = "delete="
            guard let url = components.url else { throw S3Error.malformedResponse }
            let body = Data(Self.deletionXML(keys: listable).utf8)
            do {
                let data = try await perform(
                    method: "POST", url: url, payload: .data(body), bucket: bucket, body: .data(body),
                    extraHeaders: [
                        "Content-Type": "application/xml",
                        "Content-MD5": Data(Insecure.MD5.hash(data: body)).base64EncodedString(),
                    ]
                ).data
                for refusal in try S3DeleteResultXMLParser().parse(data) where refusal.code != "NoSuchKey" {
                    failures[refusal.key] = refusal.code == "AccessDenied"
                        ? StorageProviderError.dataPlaneForbidden(account: bucket)
                        : S3Error.httpError(status: 200, code: refusal.code, message: refusal.message)
                }
            } catch S3Error.httpError(let status, _, _) where [400, 405, 501].contains(status) {
                oneByOne += listable
            }
        }

        for key in oneByOne {
            do {
                try await deleteObject(bucket: bucket, key: key)
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw error
            } catch let error as S3Error {
                if case .wrongRegion = error { throw error }
                failures[key] = error
            } catch {
                failures[key] = error
            }
        }
        return failures
    }

    static func isRepresentableInXML(_ key: String) -> Bool {
        key.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x9, 0xA, 0xD: return true
            case 0..<0x20, 0xFFFE, 0xFFFF: return false
            default: return true
            }
        }
    }

    /// Quiet, so the reply lists only failures. Whitespace is written as references:
    /// XML turns a bare carriage return into a line feed, which is another key.
    static func deletionXML(keys: [String]) -> String {
        let objects = keys.map { key in
            var escaped = ""
            for scalar in key.unicodeScalars {
                switch scalar {
                case "&": escaped += "&amp;"
                case "<": escaped += "&lt;"
                case ">": escaped += "&gt;"
                case "\r", "\n", "\t": escaped += "&#\(scalar.value);"
                default: escaped.unicodeScalars.append(scalar)
                }
            }
            return "<Object><Key>\(escaped)</Key></Object>"
        }.joined()
        return "<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>\(objects)</Delete>"
    }

    /// Whether the bucket keeps previous versions, which is what decides if a delete
    /// here can be undone. `Status` is absent on a bucket that has never had versioning
    /// turned on, and `Suspended` on one where it was turned back off — in both cases a
    /// delete is final for anything written since.
    func bucketVersioningEnabled(bucket: String) async throws -> Bool {
        guard var components = URLComponents(url: endpoint.bucketURL(bucket), resolvingAgainstBaseURL: false) else {
            throw S3Error.malformedResponse
        }
        components.percentEncodedQuery = "versioning="
        guard let url = components.url else { throw S3Error.malformedResponse }

        let data = try await perform(method: "GET", url: url, payload: .empty, bucket: bucket).data
        let body = String(data: data, encoding: .utf8) ?? ""
        return S3ErrorXMLParser.element("Status", in: body) == "Enabled"
    }

    // MARK: - Writes

    /// Single-request upload, streamed from disk. Emits `s3:ObjectCreated:Put`.
    func putObject(
        bucket: String,
        key: String,
        fileURL: URL,
        contentType: String?,
        replacesExisting: Bool = true,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else {
            throw S3Error.malformedResponse
        }
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        if !replacesExisting { headers["If-None-Match"] = "*" }

        let total = FileFingerprint(fileURL).map { Int64($0.size) } ?? 0
        let delegate = onProgress.map { report in UploadProgressDelegate { report($0, total) } }
        // Hashing the file up front would mean reading it twice; UNSIGNED-PAYLOAD is
        // S3's sanctioned answer for a streamed body over HTTPS.
        _ = try await perform(
            method: "PUT",
            url: url,
            payload: .unsigned,
            bucket: bucket,
            body: .file(fileURL),
            extraHeaders: headers,
            delegate: delegate
        )
    }

    /// S3 rejects any part but the last below 5 MiB with `EntityTooSmall`, so a caller
    /// deriving a part size from a configurable threshold can't be trusted to stay
    /// above it. Clamped rather than rejected: a smaller threshold is a legitimate
    /// request about *when* to go multipart, not about how to chunk it.
    static let minimumPartSize = 5 * 1024 * 1024

    /// S3's cap on parts per upload. At the default 8 MiB part size that tops out near
    /// 78 GiB, so a larger file has to use bigger parts or it fails at part 10,001
    /// after uploading everything before it.
    static let maximumPartCount = 10_000

    /// The part size actually used: at least what was asked for and S3's minimum, and
    /// large enough that the file fits in `maximumPartCount` parts. Rounded up to a
    /// whole MiB so the parts stay a tidy size.
    static func effectivePartSize(requested: Int, fileSize: Int64) -> Int {
        let mebibyte: Int64 = 1024 * 1024
        let needed = (fileSize + Int64(maximumPartCount) - 1) / Int64(maximumPartCount)
        let neededRounded = (needed + mebibyte - 1) / mebibyte * mebibyte
        return max(requested, minimumPartSize, Int(neededRounded))
    }

    /// Multipart upload, a few parts at a time. Emits
    /// `s3:ObjectCreated:CompleteMultipartUpload`.
    ///
    /// An abandoned multipart upload keeps billing for its stored parts, so a failure
    /// after initiation aborts rather than leaking them.
    ///
    /// With `resume`, a failed upload is left open rather than aborted, and a later
    /// call carries on with the same upload ID, skipping the parts S3 already has.
    /// Stopping (cancellation) still aborts, since that's the user giving up on it;
    /// so does a failure with no `resume` to come back to. If S3 no longer knows the
    /// upload (aborted elsewhere, or expired by a lifecycle rule), it starts over, once.
    func putObjectMultipart(
        bucket: String,
        key: String,
        fileURL: URL,
        contentType: String?,
        partSize: Int = 8 * 1024 * 1024,
        replacesExisting: Bool = true,
        resume: UploadResumeState? = nil,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let source = FileFingerprint(fileURL)
        let total = source.map { Int64($0.size) } ?? 0
        let partSize = Self.effectivePartSize(requested: partSize, fileSize: total)
        let state = resume ?? UploadResumeState()
        let earlier = state.uploadID   // read first: `prepare` forgets it when the file changed
        state.prepare(for: fileURL, chunkSize: partSize)
        if let stale = earlier, state.uploadID == nil {
            // The file changed since the last attempt: its upload can't be reused.
            await abortDetached(bucket: bucket, key: key, uploadID: stale)
        }
        let resuming = state.uploadID != nil

        do {
            try await sendParts(bucket: bucket, key: key, fileURL: fileURL, contentType: contentType, partSize: partSize, source: source, replacesExisting: replacesExisting, state: state, keepOnFailure: resume != nil, onProgress: onProgress)
        } catch S3Error.httpError(404, .some("NoSuchUpload"), _) where resuming {
            state.reset()
            state.prepare(for: fileURL, chunkSize: partSize)
            try await sendParts(bucket: bucket, key: key, fileURL: fileURL, contentType: contentType, partSize: partSize, source: source, replacesExisting: replacesExisting, state: state, keepOnFailure: resume != nil, onProgress: onProgress)
        }
    }

    private func sendParts(
        bucket: String,
        key: String,
        fileURL: URL,
        contentType: String?,
        partSize: Int,
        source: FileFingerprint?,
        replacesExisting: Bool,
        state: UploadResumeState,
        keepOnFailure: Bool,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws {
        let total = source.map { Int64($0.size) } ?? 0
        let uploadID: String
        if let existing = state.uploadID {
            uploadID = existing
        } else {
            uploadID = try await createMultipartUpload(bucket: bucket, key: key, contentType: contentType)
            state.uploadID = uploadID
        }

        do {
            let chunks = ChunkedUpload(fileURL: fileURL, fileSize: total, chunkSize: partSize, parallelism: partParallelism)
            try await chunks.run(isSent: { state.etag(forPart: $0 + 1) != nil }, onProgress: onProgress) { index, chunk, delegate in
                let etag = try await uploadPart(
                    bucket: bucket, key: key, uploadID: uploadID,
                    partNumber: index + 1, body: chunk, delegate: delegate
                )
                state.recordPart(index + 1, etag: etag)
            }
            let parts = (0..<chunks.chunkCount).compactMap { index in
                state.etag(forPart: index + 1).map { (number: index + 1, etag: $0) }
            }

            // S3 rejects a completion with zero parts, so an empty file goes up as a
            // plain PutObject instead.
            guard !parts.isEmpty else {
                try await abortMultipartUpload(bucket: bucket, key: key, uploadID: uploadID)
                state.reset()
                try await putObject(bucket: bucket, key: key, fileURL: fileURL, contentType: contentType, replacesExisting: replacesExisting, onProgress: onProgress)
                return
            }
            // Parts read before and after an edit don't belong to any one version of the
            // file, so check before making them an object.
            guard FileFingerprint(fileURL) == source else { throw StorageProviderError.sourceChanged }
            do {
                try await completeMultipartUpload(bucket: bucket, key: key, uploadID: uploadID, parts: parts, replacesExisting: replacesExisting)
            } catch {
                // The reply to a completion can be lost after S3 has acted on it. Asked
                // again, S3 has no such upload, or finds the key taken: by this very file.
                guard Self.couldFollowLostReply(error),
                      let expected = Self.multipartETag(parts: parts),
                      let landed = try? await headObject(bucket: bucket, key: key), landed.etag == expected else { throw error }
            }
            state.reset()
        } catch {
            let stopped = error is CancellationError || (error as? URLError)?.code == .cancelled
            // Kept open only if someone will come back for it: a caller that passed no
            // resume state never makes a second attempt.
            // Parts of a file that has since changed are no use to anyone either.
            let unusable = (error as? StorageProviderError) == .sourceChanged
            if stopped || unusable || !keepOnFailure {
                await abortDetached(bucket: bucket, key: key, uploadID: uploadID)
                state.reset()
            }
            throw error
        }
    }

    /// The usual way here is the user pressing Stop, which cancels the task — and
    /// URLSession refuses to start a request from a cancelled task, so an abort made
    /// inline would never leave the machine and the parts would keep billing. An
    /// unstructured task doesn't inherit the cancellation.
    func abortDetached(bucket: String, key: String, uploadID: String) async {
        await Task {
            try? await abortMultipartUpload(bucket: bucket, key: key, uploadID: uploadID)
        }.value
    }

    func createMultipartUpload(bucket: String, key: String, contentType: String?) async throws -> String {
        try await createMultipartUpload(bucket: bucket, key: key, headers: contentType.map { ["Content-Type": $0] } ?? [:])
    }

    func createMultipartUpload(bucket: String, key: String, headers: [String: String]) async throws -> String {
        guard let url = multipartURL(bucket: bucket, key: key, query: "uploads=") else {
            throw S3Error.malformedResponse
        }
        let data = try await perform(
            method: "POST",
            url: url,
            payload: .empty,
            bucket: bucket,
            extraHeaders: headers
        ).data
        guard let uploadID = S3ErrorXMLParser.element("UploadId", in: String(data: data, encoding: .utf8) ?? "") else {
            throw S3Error.malformedResponse
        }
        return uploadID
    }

    private func uploadPart(
        bucket: String,
        key: String,
        uploadID: String,
        partNumber: Int,
        body: Data,
        delegate: (any URLSessionTaskDelegate)?
    ) async throws -> String {
        guard let url = multipartURL(
            bucket: bucket,
            key: key,
            query: "partNumber=\(partNumber)&uploadId=\(SigV4Signer.encodePathSegment(uploadID))"
        ) else {
            throw S3Error.malformedResponse
        }
        // The part is already in memory, so it can be hashed properly rather than
        // sent unsigned.
        let response = try await perform(
            method: "PUT",
            url: url,
            payload: .data(body),
            bucket: bucket,
            body: .data(body),
            delegate: delegate
        ).response

        guard let etag = response.value(forHTTPHeaderField: "ETag") else {
            throw S3Error.malformedResponse
        }
        return etag
    }

    static func couldFollowLostReply(_ error: any Error) -> Bool {
        if case S3Error.httpError(404, .some("NoSuchUpload"), _) = error { return true }
        return (error as? StorageProviderError) == .alreadyExists
    }

    /// The ETag S3 gives an object assembled from `parts`: the MD5 of their MD5s, then how
    /// many there were. Nil when a part's ETag isn't an MD5, as with some encryption.
    static func multipartETag(parts: [(number: Int, etag: String)]) -> String? {
        var digests = Data()
        for part in parts.sorted(by: { $0.number < $1.number }) {
            let hex = Array(part.etag.filter { $0 != "\"" })
            guard hex.count == 32 else { return nil }
            for index in stride(from: 0, to: 32, by: 2) {
                guard let byte = UInt8(String(hex[index...index + 1]), radix: 16) else { return nil }
                digests.append(byte)
            }
        }
        let digest = Insecure.MD5.hash(data: digests).map { String(format: "%02x", $0) }.joined()
        return "\"\(digest)-\(parts.count)\""
    }

    func completeMultipartUpload(
        bucket: String,
        key: String,
        uploadID: String,
        parts: [(number: Int, etag: String)],
        replacesExisting: Bool = true
    ) async throws {
        guard let url = multipartURL(
            bucket: bucket,
            key: key,
            query: "uploadId=\(SigV4Signer.encodePathSegment(uploadID))"
        ) else {
            throw S3Error.malformedResponse
        }
        let body = Data(Self.completionXML(parts: parts).utf8)
        var headers = ["Content-Type": "application/xml"]
        if !replacesExisting { headers["If-None-Match"] = "*" }
        _ = try await perform(
            method: "POST",
            url: url,
            payload: .data(body),
            bucket: bucket,
            body: .data(body),
            extraHeaders: headers,
            mayFailWithSuccessStatus: true
        )
    }

    func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws {
        guard let url = multipartURL(
            bucket: bucket,
            key: key,
            query: "uploadId=\(SigV4Signer.encodePathSegment(uploadID))"
        ) else {
            throw S3Error.malformedResponse
        }
        _ = try await perform(method: "DELETE", url: url, payload: .empty, bucket: bucket)
    }

    /// The completion body must list parts in ascending order with their ETags exactly
    /// as returned — quotes included. The ETag is server-supplied text landing inside
    /// XML, so its metacharacters are escaped; real ETags (hex, quotes, `-N` multipart
    /// suffixes) pass through byte-for-byte.
    static func completionXML(parts: [(number: Int, etag: String)]) -> String {
        let entries = parts.sorted { $0.number < $1.number }.map { part in
            let quoted = part.etag.hasPrefix("\"") ? part.etag : "\"\(part.etag)\""
            let escaped = quoted
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "<Part><PartNumber>\(part.number)</PartNumber><ETag>\(escaped)</ETag></Part>"
        }.joined()
        return "<CompleteMultipartUpload>\(entries)</CompleteMultipartUpload>"
    }

    // MARK: - Plumbing

    func multipartURL(bucket: String, key: String, query: String) -> URL? {
        guard let base = endpoint.objectURL(bucket: bucket, key: key),
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.percentEncodedQuery = query
        return components.url
    }

    enum RequestBody {
        case data(Data)
        case file(URL)
    }

    private func signedRequest(
        method: String,
        url: URL,
        payload: SigV4Signer.Payload,
        extraHeaders: [String: String] = [:]
    ) async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let credentials = try await credentialSource.credentials(asOf: Date())
        return signer.sign(request, payload: payload, credentials: credentials, date: Date())
    }

    @discardableResult
    func perform(
        method: String,
        url: URL,
        payload: SigV4Signer.Payload,
        bucket: String? = nil,
        body: RequestBody? = nil,
        extraHeaders: [String: String] = [:],
        mayFailWithSuccessStatus: Bool = false,
        delegate: (any URLSessionTaskDelegate)? = nil
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        // Starting a multipart upload is the one request that isn't idempotent: a
        // retry after a lost response would create a second upload and orphan the
        // first. Everything else — including each part — is safe to send again.
        let createsUpload = method == "POST" && url.query(percentEncoded: true)?.hasPrefix("uploads") == true
        let policy = createsUpload ? RetryPolicy(maxAttempts: 1) : retryPolicy
        func send(_ headers: [String: String]) async throws -> (data: Data, response: HTTPURLResponse) {
            try await retryingOnceIfRejected {
                try await policy.run {
                    try await performOnce(
                        method: method, url: url, payload: payload, bucket: bucket,
                        body: body, extraHeaders: headers,
                        mayFailWithSuccessStatus: mayFailWithSuccessStatus, delegate: delegate
                    )
                }
            }
        }
        do {
            return try await send(extraHeaders)
        } catch S3Error.httpError(501, _, _) where extraHeaders["If-None-Match"] != nil && endpoint.customHost != nil {
            // Some S3-compatible services have never heard of the condition. Looking first
            // leaves a gap for someone else to write in, but it's that or no uploads.
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw S3Error.malformedResponse }
            components.percentEncodedQuery = nil
            do {
                _ = try await performOnce(
                    method: "HEAD", url: components.url ?? url, payload: .empty, bucket: bucket,
                    body: nil, extraHeaders: [:], mayFailWithSuccessStatus: false, delegate: nil
                )
                throw StorageProviderError.alreadyExists
            } catch S3Error.httpError(404, _, _) {
                return try await send(extraHeaders.filter { $0.key != "If-None-Match" })
            }
        }
    }

    /// Credentials can be refused while the cache still thinks they're good — an SSO
    /// session ended early, or keys rotated. Dropping them and asking the CLI once
    /// more costs one request, and saves the user from reconnecting.
    private func retryingOnceIfRejected<T>(_ attempt: () async throws -> T) async throws -> T {
        let started = Date()
        do {
            return try await attempt()
        } catch StorageProviderError.unauthorized {
            // Only what this attempt could have used: several requests refused together
            // would otherwise each throw away the replacement the first one fetched.
            await credentialSource.invalidate(issuedBefore: started)
            do { return try await attempt() } catch { throw credentialSource.explain(error) }
        } catch {
            throw credentialSource.explain(error)
        }
    }

    private func performOnce(
        method: String,
        url: URL,
        payload: SigV4Signer.Payload,
        bucket: String?,
        body: RequestBody?,
        extraHeaders: [String: String],
        mayFailWithSuccessStatus: Bool,
        delegate: (any URLSessionTaskDelegate)?
    ) async throws -> (data: Data, response: HTTPURLResponse) {
        let request = try await signedRequest(method: method, url: url, payload: payload, extraHeaders: extraHeaders)

        let data: Data
        let response: URLResponse
        switch body {
        case .data(let bodyData):
            (data, response) = try await session.upload(for: request, from: bodyData, delegate: delegate)
        case .file(let fileURL):
            (data, response) = try await session.upload(for: request, fromFile: fileURL, delegate: delegate)
        case nil:
            (data, response) = try await session.data(for: request)
        }

        guard let http = response as? HTTPURLResponse else {
            throw S3Error.notHTTPResponse
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        // CompleteMultipartUpload sends its 200 before it has assembled the object, to
        // keep the connection alive, and then reports a failure in the body.
        let failedAfterAll = mayFailWithSuccessStatus && S3ErrorXMLParser.element("Error", in: text) != nil
        guard (200..<300).contains(http.statusCode), !failedAfterAll else {
            throw Self.failure(
                status: http.statusCode,
                body: text,
                bucket: bucket,
                response: http,
                signedRegion: endpoint.region
            )
        }
        return (data, http)
    }

    /// `error(...)`, marked transient when trying again could work: S3's own
    /// throttling and internal errors, and a body that arrived too slowly.
    static func failure(
        status: Int,
        body: String,
        bucket: String?,
        response: HTTPURLResponse,
        signedRegion: String
    ) -> any Error {
        let mapped = error(status: status, body: body, bucket: bucket, response: response, signedRegion: signedRegion)
        let code = S3ErrorXMLParser.code(in: body)
        let transientCodes: Set<String> = ["SlowDown", "InternalError", "ServiceUnavailable", "RequestTimeout"]
        guard RetryPolicy.isTransient(status: status) || code.map(transientCodes.contains) == true else {
            return mapped
        }
        return TransientFailure(underlying: mapped, retryAfter: RetryPolicy.retryAfter(from: response))
    }

    /// Maps S3's status codes and error codes onto errors the UI can say something
    /// useful about. A 301/307 with a region header is the wrong-region case, which is
    /// recoverable by retrying elsewhere rather than a flat failure.
    static func error(
        status: Int,
        body: String,
        bucket: String?,
        response: HTTPURLResponse,
        signedRegion: String
    ) -> any Error {
        let code = S3ErrorXMLParser.code(in: body)
        // The header usually; a wrongly signed request can get it only in the body.
        let region = response.value(forHTTPHeaderField: "x-amz-bucket-region")
            ?? S3ErrorXMLParser.element("Region", in: body)

        // A mismatched `x-amz-bucket-region` means the wrong region, whatever status
        // came with it — checked first because real S3 does not answer a cross-region
        // request the way the documentation's redirect examples suggest. Measured
        // against live S3: a eu-west-1 bucket addressed as us-east-1 comes back **403
        // with this header**, not a 301. Mapping that on status alone reported it as a
        // permissions problem and sent you to IAM for a routing issue. This is also
        // what the AWS SDKs key off to retry.
        if let region, !region.isEmpty, region != signedRegion {
            return S3Error.wrongRegion(bucket: bucket ?? "", correctRegion: region)
        }

        // Error *code* is matched before bare status, deliberately. S3 answers 403 for
        // both "you may not do this" and "your signature is wrong", and collapsing them
        // sends you hunting through IAM policies for what is actually a client bug.
        // That misdiagnosis briefly masked a real signing defect during live testing.
        switch code {
        case "PermanentRedirect", "AuthorizationHeaderMalformed":
            return S3Error.wrongRegion(bucket: bucket ?? "", correctRegion: region)
        case "SignatureDoesNotMatch", "InvalidAccessKeyId", "ExpiredToken", "InvalidToken", "TokenRefreshRequired":
            return StorageProviderError.unauthorized
        case "AccessDenied":
            return StorageProviderError.dataPlaneForbidden(account: bucket ?? "")
        case "RequestTimeTooSkewed":
            // A 403, and not a permissions problem: the Mac's clock is off.
            return StorageProviderError.clockSkewed
        case "PreconditionFailed", "ConditionalRequestConflict":
            // Strata sends two conditions: "unless something is there already", and, for a
            // copy, "if the source is still the one I looked at".
            let condition = S3ErrorXMLParser.element("Condition", in: body)?.lowercased() ?? ""
            return condition.contains("copy-source") ? StorageProviderError.sourceChanged : StorageProviderError.alreadyExists
        case "InvalidObjectState", "ObjectNotInActiveTierError":
            // Archived, and also a 403: nothing to do with permissions.
            return S3Error.httpError(status: status, code: code, message: S3ErrorXMLParser.message(in: body))
        case "NoSuchBucket":
            return S3Error.noSuchBucket(bucket ?? "")
        default:
            break
        }

        switch status {
        case 301, 307:
            return S3Error.wrongRegion(bucket: bucket ?? "", correctRegion: region)
        case 401:
            return StorageProviderError.unauthorized
        case 403:
            return StorageProviderError.dataPlaneForbidden(account: bucket ?? "")
        default:
            return S3Error.httpError(status: status, code: code, message: S3ErrorXMLParser.message(in: body))
        }
    }

    /// Decodes the headers a HEAD returns. `x-amz-meta-*` is S3's user-metadata
    /// spelling, the counterpart of Azure's `x-ms-meta-*`.
    static func metadata(from response: HTTPURLResponse) -> ObjectMetadata {
        var custom: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            guard let name = name as? String, let value = value as? String else { continue }
            let lowered = name.lowercased()
            guard lowered.hasPrefix("x-amz-meta-") else { continue }
            custom[String(lowered.dropFirst("x-amz-meta-".count))] = value
        }

        return ObjectMetadata(
            size: response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? 0,
            contentType: response.value(forHTTPHeaderField: "Content-Type"),
            // S3 omits the header entirely for STANDARD, which is the common case.
            storageClass: response.value(forHTTPHeaderField: "x-amz-storage-class") ?? "STANDARD",
            etag: response.value(forHTTPHeaderField: "ETag"),
            lastModified: response.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.parseHTTPDate),
            // S3 has one object type; the field exists for Azure's block/append/page.
            blobType: nil,
            custom: custom
        )
    }

    /// RFC 7231 date, as sent in `Last-Modified`. Fixed locale and zone — a formatter
    /// that picked up the host's would fail to parse on a non-English system.
    static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}
