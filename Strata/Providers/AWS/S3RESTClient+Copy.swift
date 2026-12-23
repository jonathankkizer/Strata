import Foundation

/// Copying inside S3, where the bytes never leave it, and links that carry their own
/// permission.
extension S3RESTClient {

    /// What a copy has to know about its source first. Read from S3 rather than taken from
    /// a listing, which may be minutes old.
    struct CopySource: Sendable {
        var bucket: String
        var key: String
        var size: Int64
        var etag: String?
        /// Headers S3 doesn't carry over by itself when a copy is assembled from parts.
        var carriedHeaders: [String: String]
        /// Omitted by S3 for STANDARD, and never copied by default: without it a copy of
        /// an infrequent-access object quietly moves to the most expensive class.
        var storageClass: String?
        var tagCount: Int

        /// The key as the copy header wants it: a path, percent-encoded.
        var headerValue: String { "/\(StrictPercentEncoding.component(bucket))/\(StrictPercentEncoding.key(key))" }
    }

    func copySource(bucket: String, key: String) async throws -> CopySource {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else { throw S3Error.malformedResponse }
        let response = try await perform(method: "HEAD", url: url, payload: .empty, bucket: bucket).response
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }

        var carried: [String: String] = [:]
        for name in ["Content-Type", "Content-Encoding", "Content-Disposition", "Content-Language", "Cache-Control", "Expires"] {
            carried[name] = header(name)
        }
        for (name, value) in Self.metadata(from: response).custom { carried["x-amz-meta-\(name)"] = value }
        return CopySource(
            bucket: bucket, key: key,
            size: header("Content-Length").flatMap(Int64.init) ?? 0,
            etag: header("ETag"),
            carriedHeaders: carried,
            storageClass: header("x-amz-storage-class"),
            tagCount: header("x-amz-tagging-count").flatMap(Int.init) ?? 0
        )
    }

    /// Copies `source`, which may be in another bucket or region, without downloading it.
    /// `source` is pinned by ETag: if it's rewritten in the meantime S3 refuses, rather
    /// than copying a version nobody looked at.
    func copyObject(
        from source: CopySource,
        toBucket bucket: String,
        key: String,
        replacesExisting: Bool,
        singleRequestLimit: Int64 = CopyPlan.s3SingleRequestLimit,
        partSize: Int = 128 * 1024 * 1024,
        readTags: () async throws -> [(name: String, value: String)] = { [] },
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else { throw S3Error.malformedResponse }
        var storage: [String: String] = [:]
        if let storageClass = source.storageClass, storageClass != "STANDARD" { storage["x-amz-storage-class"] = storageClass }

        if source.size <= singleRequestLimit {
            // Metadata and tags come along by themselves.
            var headers = storage
            headers["x-amz-copy-source"] = source.headerValue
            headers["x-amz-copy-source-if-match"] = source.etag
            if !replacesExisting { headers["If-None-Match"] = "*" }
            do {
                try await perform(
                    method: "PUT", url: url, payload: .empty, bucket: bucket, body: .data(Data()),
                    extraHeaders: headers, mayFailWithSuccessStatus: true
                )
            } catch StorageProviderError.alreadyExists {
                // Sent again after a lost reply, S3 finds the key taken by this very copy.
                guard let etag = source.etag,
                      let landed = try? await headObject(bucket: bucket, key: key),
                      landed.etag == etag else { throw StorageProviderError.alreadyExists }
            }
            onProgress?(source.size, source.size)
            return
        }

        // Nothing is carried over for a copy assembled from parts, so it's all sent again.
        var headers = source.carriedHeaders.merging(storage) { $1 }
        if source.tagCount > 0 {
            headers["x-amz-tagging"] = StrictPercentEncoding.query(try await readTags())
        }
        let uploadID = try await createMultipartUpload(bucket: bucket, key: key, headers: headers)
        do {
            let parts = try await copyParts(of: source, toBucket: bucket, key: key, uploadID: uploadID, partSize: partSize, onProgress: onProgress)
            do {
                try await completeMultipartUpload(bucket: bucket, key: key, uploadID: uploadID, parts: parts, replacesExisting: replacesExisting)
            } catch {
                guard Self.couldFollowLostReply(error),
                      let expected = Self.multipartETag(parts: parts),
                      let landed = try? await headObject(bucket: bucket, key: key), landed.etag == expected else { throw error }
            }
        } catch {
            await abortDetached(bucket: bucket, key: key, uploadID: uploadID)
            throw error
        }
    }

    private func copyParts(
        of source: CopySource,
        toBucket bucket: String,
        key: String,
        uploadID: String,
        partSize requested: Int,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> [(number: Int, etag: String)] {
        let partSize = Int64(Self.effectivePartSize(requested: requested, fileSize: source.size))
        let count = Int((source.size + partSize - 1) / partSize)
        return try await withThrowingTaskGroup(of: (Int, String, Int64).self) { group in
            var parts: [(number: Int, etag: String)] = []
            var copied: Int64 = 0
            func collect() async throws {
                guard let (number, etag, bytes) = try await group.next() else { return }
                parts.append((number, etag))
                copied += bytes
                onProgress?(copied, source.size)
            }
            for index in 0..<count {
                if index >= max(1, partParallelism) { try await collect() }
                try Task.checkCancellation()
                let start = Int64(index) * partSize, end = min(start + partSize, source.size)
                group.addTask {
                    let etag = try await copyPart(of: source, range: start..<end, toBucket: bucket, key: key, uploadID: uploadID, number: index + 1)
                    return (index + 1, etag, end - start)
                }
            }
            while parts.count < count { try await collect() }
            return parts
        }
    }

    private func copyPart(of source: CopySource, range: Range<Int64>, toBucket bucket: String, key: String, uploadID: String, number: Int) async throws -> String {
        guard let url = multipartURL(bucket: bucket, key: key, query: "partNumber=\(number)&uploadId=\(SigV4Signer.encodePathSegment(uploadID))") else {
            throw S3Error.malformedResponse
        }
        var headers = [
            "x-amz-copy-source": source.headerValue,
            "x-amz-copy-source-range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)",
        ]
        headers["x-amz-copy-source-if-match"] = source.etag
        let data = try await perform(
            method: "PUT", url: url, payload: .empty, bucket: bucket, body: .data(Data()),
            extraHeaders: headers, mayFailWithSuccessStatus: true
        ).data
        // In the body here, and with its quotes escaped, where an upload has it in a header.
        guard let etag = S3ErrorXMLParser.element("ETag", in: String(data: data, encoding: .utf8) ?? "") else {
            throw S3Error.malformedResponse
        }
        return etag.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#34;", with: "\"")
    }

    func objectTags(bucket: String, key: String) async throws -> [(name: String, value: String)] {
        guard let url = multipartURL(bucket: bucket, key: key, query: "tagging=") else { throw S3Error.malformedResponse }
        return try TagSetXMLParser().parse(try await perform(method: "GET", url: url, payload: .empty, bucket: bucket).data)
    }

    /// The longest S3 lets a signed link last.
    static let longestLink: TimeInterval = 7 * 24 * 60 * 60

    /// A link anyone can read this object with until it expires.
    func temporaryLink(bucket: String, key: String, expiresIn: TimeInterval, now: Date = Date()) async throws -> TemporaryLink {
        guard let url = endpoint.objectURL(bucket: bucket, key: key) else { throw S3Error.malformedResponse }
        let credentials = try await credentialSource.credentials(asOf: now)
        let duration = min(expiresIn, Self.longestLink)
        let signed = signer.presign(url, credentials: credentials, date: now, expiresIn: Int(duration))
        let asked = now.addingTimeInterval(duration)
        return TemporaryLink(url: signed, expires: credentials.expiration.map { min($0, asked) } ?? asked)
    }
}

/// `<TagSet><Tag><Key>…</Key><Value>…</Value></Tag></TagSet>`, which both clouds use.
final class TagSetXMLParser: NSObject, XMLParserDelegate {
    private var tags: [(name: String, value: String)] = []
    private var text = "", name = "", value = ""

    func parse(_ data: Data) throws -> [(name: String, value: String)] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw parser.parserError ?? S3Error.malformedResponse }
        return tags
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) { text = "" }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "Key": name = text
        case "Value": value = text
        case "Tag": tags.append((name, value))
        default: break
        }
    }
}
