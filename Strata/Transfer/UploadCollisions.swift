import Foundation

/// Which uploads would land on something that's already there, and what to do about it.
///
/// Neither service asks before overwriting, and without versioning or soft delete the
/// old object is gone for good. So the destination is checked first, and an upload the
/// user hasn't agreed to replace anything with also says so to the service (see
/// `UploadPlan.replacesExisting`), which covers whatever the check couldn't see.
enum UploadCollisions {

    enum Resolution: Sendable { case replace, keepBoth, skip }

    /// Above this many files, one listing of the destination is cheaper than asking
    /// about each key.
    static let individualCheckLimit = 50
    private static let concurrentChecks = 8

    /// The planned keys that already exist, plus any another upload in the queue is
    /// about to create. A check that fails counts as "not there": someone allowed to
    /// write but not read can still upload, and the service refuses a real collision.
    static func existing(
        among planned: [PlannedUpload],
        in container: StorageContainer,
        provider: any StorageProvider,
        queued: Set<String> = []
    ) async -> Set<String> {
        let keys = Set(planned.map(\.key))
        var found = keys.intersection(queued)
        // Big batches come from dropped folders: files sharing a first folder below the
        // destination are looked up together, loose ones by themselves.
        let byFolder = Dictionary(grouping: planned.filter { $0.root != nil }, by: { $0.root! })
        var individually = planned.filter { $0.root == nil }.map(\.key)
        for (root, items) in byFolder {
            if items.count > individualCheckLimit, let listed = try? await provider.listAllKeys(under: root, in: container) {
                found.formUnion(keys.intersection(listed.map(\.key)))
            } else {
                individually += items.map(\.key)
            }
        }
        found.formUnion(await check(individually, in: container, provider: provider))
        return found
    }

    private static func check(_ keys: [String], in container: StorageContainer, provider: any StorageProvider) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            var remaining = keys.makeIterator()
            var found = Set<String>()
            func addNext() {
                guard let key = remaining.next() else { return }
                group.addTask { (try? await provider.objectExists(key, in: container)) == true ? key : nil }
            }
            for _ in 0..<concurrentChecks { addNext() }
            while let result = await group.next() {
                if let result { found.insert(result) }
                addNext()
            }
            return found
        }
    }

    /// Applies the user's answer. Two files in one batch bound for the same key (a
    /// `data.csv` from each of two folders) are always both kept, since the second
    /// would otherwise replace the first moments after it arrived.
    static func resolve(
        _ planned: [PlannedUpload],
        existing: Set<String>,
        by resolution: Resolution,
        isTaken: @Sendable (String) async -> Bool
    ) async -> [PlannedUpload] {
        var result: [PlannedUpload] = []
        var used = Set<String>()
        let plannedKeys = Set(planned.map(\.key))
        for var item in planned {
            let collides = existing.contains(item.key)
            if collides, resolution == .skip { continue }
            // Off unless this very key was asked about, renamed uploads included.
            item.plan.replacesExisting = false
            if used.contains(item.key) || (collides && resolution == .keepBoth) {
                item.key = await freeKey(for: item.key) { candidate in
                    if used.contains(candidate) || plannedKeys.contains(candidate) { return true }
                    return await isTaken(candidate)
                }
            } else if collides {   // and so `.replace`, the only answer left
                item.plan.replacesExisting = true
            }
            used.insert(item.key)
            result.append(item)
        }
        return result
    }

    /// `logs/report.csv` → `logs/report 2.csv`, the Finder's way.
    static func freeKey(for key: String, isTaken: (String) async -> Bool) async -> String {
        let split = key.lastIndex(of: "/").map { key.index(after: $0) } ?? key.startIndex
        let folder = key[..<split], name = String(key[split...]) as NSString
        let base = name.deletingPathExtension
        let suffix = name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        for number in 2...999 {
            let candidate = "\(folder)\(base) \(number)\(suffix)"
            if await !isTaken(candidate) { return candidate }
        }
        return "\(folder)\(base) \(UUID().uuidString)\(suffix)"
    }
}

extension StorageProvider {
    /// Whether `key` is there. Throws when the service won't say.
    func objectExists(_ key: String, in container: StorageContainer) async throws -> Bool {
        do {
            _ = try await fetchMetadata(for: StorageObject(key: key, size: 0), in: container)
            return true
        } catch S3Error.httpError(404, _, _) {
            return false
        } catch AzureBlobError.httpError(404, _, _) {
            return false
        }
    }
}
