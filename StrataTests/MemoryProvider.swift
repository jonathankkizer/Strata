import Foundation
@testable import Strata

/// A storage service in memory, that really keeps what it's given.
final class MemoryProvider: StorageProvider, @unchecked Sendable {
    struct Stored { var data: Data; var type: String?; var version: Int }

    let kind: ProviderKind
    let displayName: String
    private let lock = NSLock()
    private var buckets: [String: [String: Stored]]
    private var version = 0
    private var log: [String] = []
    /// Runs after a copy lands and before anything else can happen, to play somebody else
    /// writing at the worst moment.
    var afterCopy: (@Sendable (MemoryProvider) -> Void)?
    var refusesDeletes = false
    /// What connecting fails with, until it's taken away.
    var refusal: (any Error)?

    init(_ buckets: [String: [String: String]], name: String = "acct", kind: ProviderKind = .s3) {
        self.kind = kind
        displayName = name
        self.buckets = buckets.mapValues { $0.mapValues { Stored(data: Data($0.utf8), type: "text/plain", version: 0) } }
    }

    func keys(_ bucket: String) -> [String] { lock.withLock { (buckets[bucket] ?? [:]).keys.sorted() } }
    func text(_ bucket: String, _ key: String) -> String? { lock.withLock { buckets[bucket]?[key].map { String(decoding: $0.data, as: UTF8.self) } } }
    func put(_ bucket: String, _ key: String, _ text: String) { store(Data(text.utf8), "text/plain", bucket, key) }
    var operations: [String] { lock.withLock { log } }

    private func store(_ data: Data, _ type: String?, _ bucket: String, _ key: String) {
        lock.withLock {
            version += 1
            buckets[bucket, default: [:]][key] = Stored(data: data, type: type, version: version)
        }
    }
    private func find(_ bucket: String, _ key: String) throws -> Stored {
        guard let stored = lock.withLock({ buckets[bucket]?[key] }) else { throw S3Error.httpError(status: 404, code: "NoSuchKey", message: nil) }
        return stored
    }
    private func object(_ key: String, _ stored: Stored) -> StorageObject {
        StorageObject(key: key, size: Int64(stored.data.count), contentType: stored.type, etag: "\(stored.version)")
    }

    func listContainers() async throws -> [StorageContainer] {
        if let refusal { throw refusal }
        return lock.withLock { buckets.keys.sorted().map { StorageContainer(name: $0) } }
    }
    func listObjects(in container: StorageContainer, prefix: String) async throws -> [StorageObject] {
        let all = lock.withLock { buckets[container.name] ?? [:] }
        var folders = Set<String>(), files: [StorageObject] = []
        for (key, stored) in all where key.hasPrefix(prefix) && key != prefix {
            let rest = key.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") { folders.insert(prefix + rest[...slash]) } else { files.append(object(key, stored)) }
        }
        return (folders.map { StorageObject(key: $0, isPrefix: true) } + files).sorted { $0.key < $1.key }
    }
    func listAllKeys(under prefix: String, in container: StorageContainer) async throws -> [StorageObject] {
        lock.withLock { (buckets[container.name] ?? [:]).filter { $0.key.hasPrefix(prefix) }.map { object($0.key, $0.value) } }.sorted { $0.key < $1.key }
    }
    func fetchMetadata(for object: StorageObject, in container: StorageContainer) async throws -> ObjectMetadata {
        let stored = try find(container.name, object.key)
        return ObjectMetadata(size: Int64(stored.data.count), contentType: stored.type, etag: "\(stored.version)")
    }
    func objectURL(forKey key: String, in container: StorageContainer) -> URL? { URL(string: "s3://\(container.name)/\(StrictPercentEncoding.key(key))") }
    func upload(from fileURL: URL, toKey key: String, in container: StorageContainer, contentType: String?, plan: UploadPlan, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        if !plan.replacesExisting, text(container.name, key) != nil { throw StorageProviderError.alreadyExists }
        lock.withLock { log.append("upload \(key)") }
        store(try Data(contentsOf: fileURL), contentType, container.name, key)
    }
    func download(fromKey key: String, in container: StorageContainer, to destinationURL: URL, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        lock.withLock { log.append("download \(key)") }
        try find(container.name, key).data.write(to: destinationURL)
    }
    func copy(fromKey source: String, in sourceContainer: StorageContainer, toKey key: String, in container: StorageContainer, replacesExisting: Bool, onProgress: (@Sendable (Int64, Int64) -> Void)?) async throws {
        let stored = try find(sourceContainer.name, source)
        if !replacesExisting, text(container.name, key) != nil { throw StorageProviderError.alreadyExists }
        lock.withLock { log.append("copy \(source) \(key)") }
        store(stored.data, stored.type, container.name, key)
        afterCopy?(self)
    }
    func temporaryLink(forKey key: String, in container: StorageContainer, expiresIn: TimeInterval) async throws -> TemporaryLink {
        _ = try find(container.name, key)
        return TemporaryLink(url: URL(string: "https://\(container.name).example/\(StrictPercentEncoding.key(key))?sig=x")!, expires: Date().addingTimeInterval(expiresIn))
    }
    func delete(key: String, in container: StorageContainer) async throws {
        if refusesDeletes { throw StorageProviderError.dataPlaneForbidden(account: container.name) }
        lock.withLock {
            log.append("delete \(key)")
            buckets[container.name]?[key] = nil
        }
    }
    func deletionRecovery(in container: StorageContainer) async -> DeletionRecovery { .unknown }
}
