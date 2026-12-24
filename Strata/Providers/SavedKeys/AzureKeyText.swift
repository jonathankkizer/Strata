import Foundation

/// What somebody pasted into the key field. The portal offers four things that let you in,
/// under similar names, and all of them are worth understanding.
struct AzureKeyText: Equatable {
    var secret: AccountSecret
    /// Named by a connection string or an address, not by a bare key.
    var account: String?
    var container: String?
    var expires: Date?

    enum Problem: Error, Equatable {
        case unrecognised
        /// A government or other separate cloud, or the emulator.
        case otherCloud
        /// Its signature covers one blob, which leaves nothing to browse.
        case singleBlob
    }

    init(_ text: String) throws(Problem) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("AccountName=") || text.contains("BlobEndpoint=") || text.contains("SharedAccessSignature=") {
            var fields: [String: String] = [:]
            for part in text.split(separator: ";") {
                // The values have `=` in them too.
                let sides = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if sides.count == 2 { fields[sides[0].trimmingCharacters(in: .whitespaces)] = sides[1] }
            }
            if let suffix = fields["EndpointSuffix"], suffix != "core.windows.net" { throw .otherCloud }
            let endpoint = try fields["BlobEndpoint"].map { value throws(Problem) in try Self.place(of: value) }
            let name = fields["AccountName"] ?? endpoint?.account
            if let key = fields["AccountKey"], Self.isKey(key) {
                self.init(secret: .azureKey(key), account: name)
            } else if let signature = fields["SharedAccessSignature"] {
                self = try Self.signature(signature, account: name, container: nil)
            } else { throw .unrecognised }
        } else if text.lowercased().hasPrefix("https://") {
            guard let mark = text.firstIndex(of: "?") else { throw .unrecognised }
            let place = try Self.place(of: String(text[..<mark]))
            self = try Self.signature(String(text[mark...]), account: place.account, container: place.container)
        } else if text.contains("sig=") {
            self = try Self.signature(text, account: nil, container: nil)
        } else if Self.isKey(text) {
            self.init(secret: .azureKey(text))
        } else { throw .unrecognised }
    }

    private init(secret: AccountSecret, account: String? = nil, container: String? = nil, expires: Date? = nil) {
        (self.secret, self.account, self.container, self.expires) = (secret, account, container, expires)
    }

    /// Account keys are 64 bytes.
    private static func isKey(_ text: String) -> Bool { Data(base64Encoded: text)?.count == 64 }

    private static func place(of address: String) throws(Problem) -> (account: String, container: String?) {
        guard let url = URL(string: address), let host = url.host()?.lowercased() else { throw .unrecognised }
        guard host.hasSuffix(".blob.core.windows.net") else { throw .otherCloud }
        let account = String(host.dropLast(".blob.core.windows.net".count))
        guard AzureStorageEndpoint.isValidAccountName(account) else { throw .unrecognised }
        return (account, url.pathComponents.first { $0 != "/" })
    }

    private static func signature(_ text: String, account: String?, container: String?) throws(Problem) -> AzureKeyText {
        // Taken apart and put back together, as it may have been decoded on its way here.
        let query = text.trimmingCharacters(in: CharacterSet(charactersIn: "?"))
        let items = query.split(separator: "&").compactMap { item -> (name: String, value: String)? in
            let sides = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard sides.count == 2 else { return nil }
            return (sides[0], sides[1].removingPercentEncoding ?? sides[1])
        }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("sig")?.isEmpty == false, value("sv") != nil else { throw .unrecognised }
        if let resource = value("sr"), !["c", "d"].contains(resource) { throw .singleBlob }
        return AzureKeyText(
            secret: .azureSAS(StrictPercentEncoding.query(items)), account: account, container: container,
            expires: value("se").flatMap(date)
        )
    }

    /// Written with a time or without.
    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601.year().month().day()))
    }

    /// Whether this is for one container, whose name is needed.
    var isForOneContainer: Bool {
        if case .azureSAS(let query) = secret { return query.contains(/(^|&)sr=/) }
        return false
    }
}
