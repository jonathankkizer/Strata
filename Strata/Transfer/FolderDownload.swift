import Foundation

/// Downloads everything under a folder into a folder on disk.
@MainActor
enum FolderDownload {

    /// Lists `folder`, makes its folders at `destination`, and queues its files. Returns once
    /// they're queued; `onFinish` reports when the last one ends, with the first failure.
    static func start(
        _ folder: StorageObject,
        in container: StorageContainer,
        provider: any StorageProvider,
        to destination: URL,
        queue: TransferQueue = .shared,
        onFinish: ((Error?) -> Void)? = nil
    ) async throws {
        let contents = try await provider.listAllKeys(under: folder.key, in: container)
        let plan = await Task.detached(priority: .userInitiated) { FolderDownloadPlan(contents, under: folder.key) }.value

        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for path in plan.folders {
            try manager.createDirectory(at: destination.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        guard !plan.files.isEmpty else {
            onFinish?(nil)
            return
        }
        let ending = Ending(waitingFor: plan.files.count, report: onFinish)
        queue.batchUpdates {
            for (object, path) in plan.files {
                queue.enqueueDownload(
                    object: object, container: container, to: destination.appendingPathComponent(path),
                    provider: provider, onFinish: { ending.finished($0) }
                )
            }
        }
    }

    private final class Ending {
        private var remaining: Int
        private var failure: Error?
        private let report: ((Error?) -> Void)?

        init(waitingFor count: Int, report: ((Error?) -> Void)?) {
            remaining = count
            self.report = report
        }

        func finished(_ error: Error?) {
            failure = failure ?? error
            remaining -= 1
            if remaining == 0 { report?(failure) }
        }
    }
}
