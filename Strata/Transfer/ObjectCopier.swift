import Foundation

/// The new copy is there and whole, but the original couldn't be removed.
struct OriginalKeptError: LocalizedError {
    let reason: String
    var errorDescription: String? { String(localized: "Copied, but the original couldn\u{2019}t be deleted: \(reason)") }
}

/// Copies one object, and for a rename removes the original afterwards.
///
/// Neither cloud can rename. What looks like one is a copy and then a delete, so the
/// original goes only once the copy has been looked at and found whole.
struct ObjectCopier: Sendable {
    var sourceKey: String
    var sourceContainer: StorageContainer
    var source: any StorageProvider
    var key: String
    var container: StorageContainer
    var destination: any StorageProvider
    var replacesExisting: Bool
    var removesOriginal: Bool

    var isRelayed: Bool { source.account != destination.account }

    /// Returns what the source was when it was copied, for `removeOriginal` to check
    /// against.
    func copy(
        upload: UploadResumeState,
        download: DownloadResumeState,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> ObjectMetadata {
        let original = try await source.fetchMetadata(for: StorageObject(key: sourceKey), in: sourceContainer)
        if isRelayed {
            try await relay(original, upload: upload, download: download, onProgress: onProgress)
        } else {
            try await destination.copy(fromKey: sourceKey, in: sourceContainer, toKey: key, in: container, replacesExisting: replacesExisting, onProgress: onProgress)
        }
        return original
    }

    /// Deletes the source of a rename, if what was copied is still what's there.
    func removeOriginal(_ original: ObjectMetadata) async throws {
        let copied = try await destination.fetchMetadata(for: StorageObject(key: key), in: container)
        guard copied.size == original.size else { throw StorageProviderError.sourceChanged }
        do {
            let now = try await source.fetchMetadata(for: StorageObject(key: sourceKey), in: sourceContainer)
            // Written to since. Deleting it would lose something nobody has a copy of.
            guard now.etag == original.etag, now.size == original.size else { throw StorageProviderError.sourceChanged }
            try await source.delete(key: sourceKey, in: sourceContainer)
        } catch S3Error.httpError(404, _, _) {
            return   // already gone, which is what was wanted
        } catch AzureBlobError.httpError(404, _, _) {
            return
        } catch where !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
            throw OriginalKeptError(reason: StorageErrorText.summary(for: error, kind: source.kind))
        }
    }

    /// Between accounts neither side can read the other, so it comes down here and goes up
    /// again. Each way counts for half of the progress.
    private func relay(
        _ original: ObjectMetadata,
        upload: UploadResumeState,
        download: DownloadResumeState,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("strata-relay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("object")
        try await source.download(fromKey: sourceKey, in: sourceContainer, to: file, resume: download) { done, _ in
            onProgress(done / 2, original.size)
        }
        try Task.checkCancellation()
        guard FileFingerprint(file).map({ Int64($0.size) }) == original.size else { throw StorageProviderError.sourceChanged }
        var plan = UploadPlan(byteCount: original.size, target: .default(for: destination.kind))
        plan.replacesExisting = replacesExisting
        try await destination.upload(from: file, toKey: key, in: container, contentType: original.contentType, plan: plan, resume: upload) { done, _ in
            onProgress((original.size + done) / 2, original.size)
        }
    }
}
