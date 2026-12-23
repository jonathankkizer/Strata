import Foundation

/// Where S3 requests go, and in which addressing style.
///
/// Two axes, both of which matter:
///
/// **Addressing.** AWS wants virtual-hosted style (`bucket.s3.region.amazonaws.com`)
/// and has deprecated path-style for new buckets. But S3-compatible services — MinIO,
/// Backblaze, Ceph — generally require path-style (`host/bucket/key`), and a bucket
/// name that isn't DNS-safe (dots, uppercase) can't be virtual-hosted at all.
///
/// **Host.** A custom host is what makes MinIO/R2/Backblaze work, which is both a real
/// product feature and the only way to integration-test this without an AWS account.
struct S3Endpoint: Sendable, Hashable {

    enum Addressing: Sendable, Hashable {
        case virtualHosted
        case path
    }

    /// Region used for signing and, for AWS, in the hostname.
    var region: String
    /// Non-nil for an S3-compatible service. Nil means real AWS.
    var customHost: URL?
    var addressing: Addressing

    init(region: String, customHost: URL? = nil, addressing: Addressing? = nil) {
        // It becomes part of the hostname, and a profile's region is whatever was typed
        // into ~/.aws/config; `us-east-1 # prod` isn't a URL. S3 names the right region
        // on the first request if this guess is wrong.
        self.region = Self.isValidRegion(region) ? region : "us-east-1"
        self.customHost = customHost
        // A custom host almost always means path-style; AWS defaults to virtual-hosted.
        self.addressing = addressing ?? (customHost == nil ? .virtualHosted : .path)
    }

    /// A bucket name can only be a hostname label if it's DNS-safe. Dots break TLS
    /// certificate matching against `*.s3.amazonaws.com`, and uppercase isn't valid in
    /// a hostname — so those buckets must be addressed path-style regardless of
    /// configuration.
    static func isDNSCompatible(bucket: String) -> Bool {
        guard (3...63).contains(bucket.count) else { return false }
        guard !bucket.contains(".") else { return false }
        guard bucket == bucket.lowercased() else { return false }
        guard let first = bucket.first, let last = bucket.last,
              first.isLetter || first.isNumber, last.isLetter || last.isNumber else { return false }
        return bucket.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
    }

    /// Whether a string is plausibly an AWS region. Regions are interpolated into
    /// host position (`s3.<region>.amazonaws.com`), and a wrong-region redirect
    /// carries the region as a server-supplied string — so anything beyond
    /// lowercase-alnum-hyphen must be rejected before it's adopted, not signed and
    /// sent to whatever host it names.
    static func isValidRegion(_ region: String) -> Bool {
        (1...32).contains(region.count) && region.allSatisfy { character in
            character.isASCII && (character.isNumber || (character.isLetter && character.isLowercase) || character == "-")
        }
    }

    /// The service-level URL, for operations with no bucket (ListBuckets).
    var serviceURL: URL {
        if let customHost { return customHost }
        return URL(string: "https://\(awsHost)")!
    }

    /// us-east-1 is reachable at the regionless endpoint; every other region needs its
    /// own, or S3 answers 301 with no useful body. China's regions are a separate AWS,
    /// on a domain of their own.
    private var awsHost: String {
        if region == "us-east-1" { return "s3.amazonaws.com" }
        return "s3.\(region).amazonaws.com" + (region.hasPrefix("cn-") ? ".cn" : "")
    }

    /// Whether one endpoint knows where every bucket is. Only in AWS's main partition.
    var isGlobalLookupAvailable: Bool {
        customHost == nil && !region.hasPrefix("cn-") && !region.hasPrefix("us-gov-")
    }

    /// The base URL for a bucket, in whichever addressing style applies.
    func bucketURL(_ bucket: String) -> URL {
        let usePathStyle = addressing == .path || !Self.isDNSCompatible(bucket: bucket)
        if usePathStyle {
            return serviceURL.appendingPathComponent(bucket)
        }
        if let customHost {
            // Virtual-hosted against a custom host: prefix the bucket onto its host.
            guard let host = customHost.host,
                  var components = URLComponents(url: customHost, resolvingAgainstBaseURL: false) else {
                return customHost.appendingPathComponent(bucket)
            }
            components.host = "\(bucket).\(host)"
            return components.url ?? customHost.appendingPathComponent(bucket)
        }
        return URL(string: "https://\(bucket).\(awsHost)")!
    }

    /// The URL for an object. The key is encoded with SigV4's stricter rules and
    /// appended without re-encoding, so what is signed matches what is sent.
    func objectURL(bucket: String, key: String) -> URL? {
        let base = bucketURL(bucket)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        let encodedKey = SigV4Signer.encodeKey(key)
        let basePath = components.percentEncodedPath
        components.percentEncodedPath = basePath.hasSuffix("/")
            ? basePath + encodedKey
            : basePath + "/" + encodedKey
        return components.url
    }

    /// Same region, different host — used when S3 reports that a bucket lives
    /// elsewhere and the request has to be reissued against the right endpoint.
    func with(region newRegion: String) -> S3Endpoint {
        S3Endpoint(region: newRegion, customHost: customHost, addressing: addressing)
    }
}
