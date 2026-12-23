import Foundation

enum TransferState: Sendable, Equatable {
    case queued
    case running
    case completed
    case cancelled
    case failed(String)
}

/// Which way the bytes move. Uploads and copies write, and so carry a plan and the storage
/// event it predicts; downloads do not, because reads emit no event.
enum TransferDirection: Sendable, Equatable {
    case upload
    case download
    /// From one key to another. Its `key`, `container` and `provider` are where it's going.
    case copy

    /// Whether finishing one changes what's in a bucket.
    var writes: Bool { self != .download }
}

extension Notification.Name {
    /// Structural changes: a transfer was added, started, finished, or cleared.
    static let transferQueueDidChange = Notification.Name("StrataTransferQueueDidChange")
    /// Frequent, coalesced byte-progress ticks.
    static let transferQueueProgress = Notification.Name("StrataTransferQueueProgress")
    /// Posted when new transfers are enqueued, so the UI can reveal the queue.
    static let transferQueueDidEnqueue = Notification.Name("StrataTransferQueueDidEnqueue")
}

/// One transfer in the queue — an upload or a download. A reference type so progress
/// updates mutate in place and the table reflects them without rebuilding the model.
/// MainActor-isolated — it is only ever touched from the UI/queue on the main actor.
@MainActor
final class TransferItem {
    let id = UUID()
    let direction: TransferDirection
    /// Display name: the file name at whichever end is local.
    private(set) var fileName: String
    /// Human-readable "where it's going": the remote folder for an upload, the local
    /// folder for a download.
    let destination: String
    let key: String
    let container: StorageContainer
    /// The local end of the transfer — the source file for an upload, the destination
    /// file for a download.
    private(set) var localURL: URL
    let contentType: String?
    /// Uploads only: the plan whose predicted REST operation drives the write.
    let plan: UploadPlan?
    let provider: any StorageProvider
    /// Expected size. For a download this comes from the listing, which is
    /// authoritative enough for progress even when the service omits Content-Length.
    let byteCount: Int64
    /// Uploads only: the event this transfer will emit — a row badge. Provider-neutral,
    /// so the badge reads `PutBlockList` on Azure and `s3:ObjectCreated:Put` on S3
    /// without the row knowing which cloud it is showing.
    let predictedEvent: PredictedWriteEvent?

    /// Called once when the transfer reaches a terminal state. Used by the
    /// drag-to-Finder file promise, which must not signal Finder until the bytes
    /// have actually landed.
    var onFinish: ((Error?) -> Void)?

    /// Downloads only: whether the user agreed to overwrite `localURL`.
    var replacesExisting = false

    /// What earlier attempts got onto the service (uploads) or down to disk
    /// (downloads), so Retry carries on from there. Kept for the item's life.
    /// Copies only.
    let copier: ObjectCopier?
    /// Copies only: what the source was when it was copied, so that Retry on a rename that
    /// stopped halfway finishes the job instead of finding its own copy in the way.
    var copiedOriginal: ObjectMetadata?

    /// Whether the service does the work itself, so that it costs this Mac nothing.
    var isServerSide: Bool { copier.map { !$0.isRelayed } ?? false }

    let uploadResume = UploadResumeState()
    let downloadResume = DownloadResumeState()

    var bytesTransferred: Int64 = 0
    var rate = TransferRate()
    var state: TransferState = .queued
    var task: Task<Void, Never>?

    /// An upload: `fileURL` on disk → `key` in `container`.
    init(
        uploadFrom fileURL: URL,
        key: String,
        container: StorageContainer,
        destination: String,
        contentType: String?,
        plan: UploadPlan,
        provider: any StorageProvider
    ) {
        self.direction = .upload
        self.localURL = fileURL
        self.fileName = fileURL.lastPathComponent
        self.key = key
        self.container = container
        self.destination = destination
        self.contentType = contentType
        self.plan = plan
        self.provider = provider
        self.byteCount = plan.byteCount
        self.predictedEvent = plan.predictedEvent
        self.copier = nil
    }

    /// A copy, or half of a rename.
    init(copier: ObjectCopier, byteCount: Int64, contentType: String?, destination: String) {
        direction = .copy
        localURL = FileManager.default.temporaryDirectory
        fileName = CopyPlanning.name(of: copier.key)
        key = copier.key
        container = copier.container
        self.destination = destination
        self.contentType = contentType
        plan = nil
        provider = copier.destination
        self.byteCount = byteCount
        predictedEvent = CopyPlan(byteCount: byteCount, target: .default(for: copier.destination.kind), isRelayed: copier.isRelayed).predictedEvent
        self.copier = copier
    }

    /// A download: `key` in `container` → `destinationURL` on disk.
    init(
        downloadKey key: String,
        container: StorageContainer,
        to destinationURL: URL,
        byteCount: Int64,
        contentType: String?,
        provider: any StorageProvider
    ) {
        self.direction = .download
        self.localURL = destinationURL
        self.fileName = destinationURL.lastPathComponent
        self.key = key
        self.container = container
        self.destination = (destinationURL.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        self.contentType = contentType
        self.plan = nil
        self.provider = provider
        self.byteCount = byteCount
        self.predictedEvent = nil
        self.copier = nil
    }

    /// Reports the ending once: a retry must not signal a waiting file promise twice.
    func finish(_ error: Error?) {
        let report = onFinish
        onFinish = nil
        report?(error)
    }

    /// Records where a download ended up, which isn't where it was headed if another
    /// file took that name in the meantime.
    func landed(at url: URL) {
        localURL = url
        fileName = url.lastPathComponent
    }

    var fractionCompleted: Double {
        if state == .completed { return 1 }
        guard byteCount > 0 else { return 0 }
        return min(1, Double(bytesTransferred) / Double(byteCount))
    }

    var isActive: Bool { state == .queued || state == .running }

    var isRetryable: Bool {
        if case .failed = state { return true }
        return state == .cancelled
    }

    /// True once a completed download's file is on disk and can be revealed.
    var canRevealInFinder: Bool {
        direction == .download && state == .completed
    }
}
