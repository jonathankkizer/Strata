import Foundation

/// A place other than AWS that speaks S3's protocol, as saved from the Connect sheet.
///
/// Where it is and which profile to use, never the keys: those are in the Keychain, or in
/// `~/.aws` when it uses a profile.
struct S3Service: Codable, Hashable, Sendable {
    var name: String
    var endpoint: URL
    /// The AWS profile with its keys. Nil when they're in the Keychain.
    var profile: String?
    /// Most of these services ignore it, but it's part of every signature. `auto` for R2.
    var region: String
    /// The only bucket its keys are for, when they can't list the rest.
    var bucket: String?

    enum Problem: Error, Equatable {
        case notAnAddress
        /// Plain http is fine for a server on this network and nowhere else: object
        /// contents would cross the internet readable by anybody on the way.
        case insecure
    }

    /// Reads what somebody typed: `localhost:9000`, `https://….r2.cloudflarestorage.com/`.
    static func endpoint(from text: String) throws(Problem) -> URL {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            let host = URLComponents(string: "https://" + trimmed)?.host ?? ""
            withScheme = (isLocal(host: host) ? "http://" : "https://") + trimmed
        }
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty, !host.contains(" "),
              components.user == nil, components.query == nil, components.fragment == nil else { throw .notAnAddress }
        guard scheme == "https" || isLocal(host: host) else { throw .insecure }
        components.scheme = scheme
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let url = components.url else { throw .notAnAddress }
        return url
    }

    /// Whether a host can only be on this Mac or its own network.
    static func isLocal(host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.isEmpty { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host == "::1" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        if octets.count == 4, let a = octets[0], let b = octets[1], octets[2] != nil, octets[3] != nil {
            return a == 127 || a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
        }
        return !host.contains(".") && !host.contains(":")
    }
}

/// The saved services, by name. An S3-compatible account is only a name wherever it's
/// remembered (a favorite, the last session), and this is what the name stands for.
struct S3ServiceStore {
    private static let key = "S3Services"
    var defaults: UserDefaults = .strata
    var secrets: any SecretStore = Secrets.shared

    var services: [S3Service] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return ((try? JSONDecoder().decode([S3Service].self, from: data)) ?? [])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func service(named name: String) -> S3Service? { services.first { $0.name == name } }

    /// Adds it, or changes the one already saved under its name.
    func save(_ service: S3Service) { write(services.filter { $0.name != service.name } + [service]) }

    /// And its keys, if they're Strata's to look after.
    func remove(named name: String) throws {
        try secrets.remove(for: ProviderAccount(kind: .s3Compatible, name: name))
        write(services.filter { $0.name != name })
    }

    private func write(_ services: [S3Service]) {
        if let data = try? JSONEncoder().encode(services) { defaults.set(data, forKey: Self.key) }
    }
}
