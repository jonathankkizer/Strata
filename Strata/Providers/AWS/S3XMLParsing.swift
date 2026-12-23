import Foundation

/// S3's list APIs return XML. Parsed with Foundation's `XMLParser` — the same choice,
/// and the same streaming-delegate shape, as the Azure list parsers, so there is one
/// pattern in the codebase rather than two.
///
/// Internal rather than private so `@testable` can reach them: these parsers decide
/// what the browser shows, and a listing that silently drops keys or mis-reads a size
/// is the kind of bug that is invisible until it matters.

// MARK: - ListBuckets

final class S3BucketListXMLParser: NSObject, XMLParserDelegate {

    private var buckets: [StorageContainer] = []
    private var currentElement = ""
    private var currentText = ""
    private var currentName: String?
    private var parseError: (any Error)?

    func parse(_ data: Data) throws -> [StorageContainer] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else {
            throw parseError ?? S3Error.malformedResponse
        }
        return buckets
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        currentElement = elementName
        currentText = ""
        if elementName == "Bucket" { currentName = nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "Name":
            currentName = text
        case "Bucket":
            if let name = currentName, !name.isEmpty {
                // ListBuckets doesn't report a region per bucket; it's resolved
                // separately, on demand.
                buckets.append(StorageContainer(name: name))
            }
            currentName = nil
        default:
            break
        }
        currentText = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred error: any Error) {
        parseError = error
    }
}

// MARK: - ListObjectsV2

/// One page of a listing: objects, "folders", and the token for the next page.
struct S3ObjectPage: Sendable, Equatable {
    var objects: [StorageObject]
    var continuationToken: String?
    var isTruncated: Bool
}

final class S3ObjectListXMLParser: NSObject, XMLParserDelegate {

    /// Set when the request asked for `encoding-type=url`. Keys are then decoded here,
    /// which is what lets a key with leading or trailing spaces, or a control character
    /// XML can't carry, come through intact.
    private let isURLEncoded: Bool
    /// A zero-byte `folder/` key is the console's placeholder for an empty folder.
    /// Browsing (with a delimiter) hides it, since the folder already shows as a
    /// common prefix. A full-key listing keeps it, because a folder delete that skipped
    /// it would leave the folder standing.
    private let keepsFolderMarkers: Bool

    init(isURLEncoded: Bool = false, keepsFolderMarkers: Bool = false) {
        self.isURLEncoded = isURLEncoded
        self.keepsFolderMarkers = keepsFolderMarkers
    }

    private var objects: [StorageObject] = []
    private var continuationToken: String?
    private var isTruncated = false

    private var currentText = ""
    private var inContents = false
    private var inCommonPrefixes = false

    private var key: String?
    private var size: Int64 = 0
    private var lastModified: Date?
    private var etag: String?
    private var storageClass: String?

    private var parseError: (any Error)?

    /// S3 timestamps are ISO 8601 with milliseconds. Instance-level rather than static
    /// because `ISO8601DateFormatter` isn't `Sendable`; a parser is created per page, so
    /// this is still built once per listing rather than once per row.
    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let fallbackDateFormatter = ISO8601DateFormatter()

    /// S3's URL encoding is form-style: a space arrives as `+`, and a literal `+` as
    /// `%2B` (verified against live S3), so `+` has to become a space before the
    /// percent-decoding, not after.
    private func decodedKey(_ raw: String) -> String {
        guard isURLEncoded else { return raw }
        return raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw
    }

    func parse(_ data: Data) throws -> S3ObjectPage {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else {
            throw parseError ?? S3Error.malformedResponse
        }
        return S3ObjectPage(
            objects: objects,
            continuationToken: continuationToken,
            isTruncated: isTruncated
        )
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        currentText = ""
        switch elementName {
        case "Contents":
            inContents = true
            resetFields()
        case "CommonPrefixes":
            inCommonPrefixes = true
            key = nil
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        // Keys are taken verbatim, never trimmed: "report.csv " and "report.csv" are
        // different objects, and acting on one when the user picked the other is how
        // the wrong thing gets downloaded or deleted.
        case "Key" where inContents:
            key = decodedKey(currentText)
        case "Prefix" where inCommonPrefixes:
            key = decodedKey(currentText)
        case "Size":
            size = Int64(text) ?? 0
        case "LastModified":
            lastModified = dateFormatter.date(from: text) ?? fallbackDateFormatter.date(from: text)
        case "ETag":
            // S3 quotes ETags in XML exactly as in the header.
            etag = text
        case "StorageClass":
            storageClass = text
        case "NextContinuationToken":
            continuationToken = text.isEmpty ? nil : text
        case "IsTruncated":
            isTruncated = (text == "true")
        case "Contents":
            if let key, !key.isEmpty, keepsFolderMarkers || !key.hasSuffix("/") || size > 0 {
                objects.append(StorageObject(
                    key: key,
                    size: size,
                    lastModified: lastModified,
                    storageClass: storageClass,
                    etag: etag,
                    isPrefix: false
                ))
            }
            inContents = false
            resetFields()
        case "CommonPrefixes":
            if let key, !key.isEmpty {
                objects.append(StorageObject(key: key, isPrefix: true))
            }
            inCommonPrefixes = false
            self.key = nil
        default:
            break
        }
        currentText = ""
    }

    func parser(_ parser: XMLParser, parseErrorOccurred error: any Error) {
        parseError = error
    }

    private func resetFields() {
        key = nil
        size = 0
        lastModified = nil
        etag = nil
        storageClass = nil
    }
}

// MARK: - DeleteObjects

/// The keys a DeleteObjects request couldn't remove. The ones it did aren't listed,
/// because Strata asks for a quiet reply.
final class S3DeleteResultXMLParser: NSObject, XMLParserDelegate {

    struct Refusal: Equatable {
        var key = ""
        var code = ""
        var message: String?
    }

    private var refusals: [Refusal] = []
    private var current: Refusal?
    private var text = ""

    func parse(_ data: Data) throws -> [Refusal] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { throw S3Error.malformedResponse }
        return refusals
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        text = ""
        if elementName == "Error" { current = Refusal() }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "Key": current?.key = text
        case "Code": current?.code = text
        case "Message": current?.message = text
        case "Error":
            if let current { refusals.append(current) }
            current = nil
        default: break
        }
    }
}

// MARK: - Errors and small responses

/// S3 error bodies are XML: `<Error><Code>..</Code><Message>..</Message></Error>`.
/// The code is what distinguishes "no such bucket" from "access denied", which is the
/// difference between a useful message and a shrug.
enum S3ErrorXMLParser {

    static func code(in body: String) -> String? {
        element("Code", in: body)
    }

    static func message(in body: String) -> String? {
        element("Message", in: body)
    }

    /// Also used for the single-value responses (`GetBucketLocation`,
    /// `CreateMultipartUpload`'s `UploadId`), which don't warrant a delegate parser.
    ///
    /// The opening tag may carry attributes, and a root element generally does:
    /// `GetBucketLocation` answers
    /// `<LocationConstraint xmlns="http://s3.amazonaws.com/doc/2006-03-01/">eu-west-1</…>`.
    /// Matching only the bare `<LocationConstraint>` silently found nothing and every
    /// bucket resolved to the us-east-1 default — caught against live S3, since the
    /// fixtures had been written without the namespace.
    static func element(_ name: String, in body: String) -> String? {
        var searchStart = body.startIndex
        while let open = body.range(of: "<\(name)", range: searchStart..<body.endIndex) {
            // The next character must end the tag or begin an attribute, or this is a
            // longer element name that merely starts the same way.
            guard let following = body[open.upperBound...].first else { return nil }
            guard following == ">" || following.isWhitespace else {
                searchStart = open.upperBound
                continue
            }
            guard let tagEnd = body.range(of: ">", range: open.upperBound..<body.endIndex),
                  let close = body.range(of: "</\(name)>", range: tagEnd.upperBound..<body.endIndex) else {
                return nil
            }
            let value = String(body[tagEnd.upperBound..<close.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        return nil
    }
}
