import Foundation

extension URLSessionConfiguration {
    /// For anything that carries credentials. The standard configuration keeps a cache
    /// on disk that stores each request with its headers, so every listing left a usable
    /// Azure token or AWS session token, and the names of private objects, in plain text
    /// in ~/Library/Caches.
    static var strataPrivate: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }
}

extension URLSession {
    /// The session for every storage and management request.
    static let strataPrivate = URLSession(configuration: .strataPrivate)
}

/// Removes what versions before the private session left in the app's cache folder.
/// Run at launch, before anything opens the cache.
enum LegacyResponseCache {
    static func remove(from folder: URL? = defaultFolder) {
        guard let folder else { return }
        for name in ["Cache.db", "Cache.db-wal", "Cache.db-shm", "fsCachedData"] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private static var defaultFolder: URL? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(identifier)
    }
}
