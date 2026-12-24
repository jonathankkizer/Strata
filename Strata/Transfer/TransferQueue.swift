import Foundation

/// App-wide transfer queue — uploads and downloads share one queue, one concurrency
/// budget, and one progress ring, the way a Mac file-transfer client should. Reports
/// real byte progress and supports cancel and retry. Cancellation rides on structured
/// concurrency: each transfer runs in a `Task`, and cancelling it cancels the
/// in-flight URLSession task. MainActor-isolated; observers subscribe via
/// NotificationCenter so the toolbar ring and the popover stay in sync.
@MainActor
final class TransferQueue {

    static let shared = TransferQueue()

    private(set) var transfers: [TransferItem] = []
    private let maxConcurrent = 2
    /// Copies inside an account happen on the service, so more can go at once: renaming a
    /// folder of a thousand objects two at a time would be mostly waiting for replies.
    private let maxServerSide = 8
    private var progressPostScheduled = false

    init() {}

    // MARK: - Public API

    func enqueueUpload(
        fileURL: URL,
        key: String,
        container: StorageContainer,
        destination: String,
        contentType: String?,
        plan: UploadPlan,
        provider: any StorageProvider
    ) {
        enqueue(TransferItem(
            uploadFrom: fileURL,
            key: key,
            container: container,
            destination: destination,
            contentType: contentType,
            plan: plan,
            provider: provider
        ))
    }

    /// Enqueues a download of `object` to `destinationURL`. `onFinish` fires once the
    /// transfer reaches a terminal state — the drag-to-Finder file promise uses it to
    /// tell Finder the file has actually landed.
    ///
    /// `replacingExisting` is for a destination the user has agreed to overwrite, as a
    /// save panel asks. Otherwise a file that turned up there since — the transfer may
    /// have waited in the queue, or be a retry an hour later — is left alone and the
    /// download takes the next free name.
    func enqueueDownload(
        object: StorageObject,
        container: StorageContainer,
        to destinationURL: URL,
        provider: any StorageProvider,
        replacingExisting: Bool = false,
        onFinish: ((Error?) -> Void)? = nil
    ) {
        let item = TransferItem(
            downloadKey: object.key,
            container: container,
            to: destinationURL,
            byteCount: object.size,
            contentType: object.contentType,
            provider: provider
        )
        item.replacesExisting = replacingExisting
        item.onFinish = onFinish
        enqueue(item)
    }

    func enqueueCopy(_ copier: ObjectCopier, byteCount: Int64, contentType: String?, destination: String, onFinish: ((Error?) -> Void)? = nil) {
        let item = TransferItem(copier: copier, byteCount: byteCount, contentType: contentType, destination: destination)
        item.onFinish = onFinish
        enqueue(item)
    }

    /// Local paths that downloads still own but may not have written yet. Collision
    /// checks must treat these as taken: the file isn't on disk until the transfer
    /// finishes, so `fileExists` alone would let a second download of another
    /// `data.csv` pick the same name and overwrite the first. Unfinished includes failed
    /// and cancelled items, since Retry writes back to the same place.
    var claimedDownloadPaths: Set<String> {
        Set(transfers.lazy
            .filter { $0.direction == .download && $0.state != .completed }
            .map { $0.localURL.standardizedFileURL.path })
    }

    /// Keys that unfinished uploads and copies are headed for, which nothing on the service shows yet.
    func claimedUploadKeys(in container: StorageContainer, account: ProviderAccount) -> Set<String> {
        Set(transfers.lazy
            .filter { $0.direction.writes && $0.isActive && $0.container.name == container.name && $0.provider.account == account }
            .map(\.key))
    }

    private func enqueue(_ item: TransferItem) {
        joinBatch(item)
        transfers.insert(item, at: 0)   // newest on top
        postChange()
        if isBatching { batchEnqueued = true } else { postEnqueue() }
        startEligible()
    }

    /// Makes several changes and tells everyone once. Each announcement has the list
    /// redrawn and every window look through the queue, so adding a folder of thousands
    /// one at a time held up the whole app.
    func batchUpdates(_ changes: () -> Void) {
        guard !isBatching else { return changes() }
        isBatching = true
        changes()
        isBatching = false
        postChange()
        if batchEnqueued {
            batchEnqueued = false
            postEnqueue()
        }
        startEligible()
    }

    private var isBatching = false
    private var batchEnqueued = false

    private func postEnqueue() {
        NotificationCenter.default.post(name: .transferQueueDidEnqueue, object: self)
    }

    /// Stops everything still to do. Each one can be retried, as if stopped by hand.
    func cancelAll() {
        batchUpdates { transfers.filter(\.isActive).forEach(cancel) }
    }

    func cancel(_ item: TransferItem) {
        guard item.isActive else { return }
        item.task?.cancel()
        if item.state == .queued {
            item.state = .cancelled
            // It never got as far as a task to report this, and a Finder drag waits on
            // its file promise until told.
            item.finish(CancellationError())
            postChange()
            startEligible()
        }
    }

    func retry(_ item: TransferItem) {
        guard item.isRetryable else { return }
        joinBatch(item)
        item.state = .queued
        postChange()
        startEligible()
    }

    func clearFinished() {
        let cleared = transfers.filter { !$0.isActive }
        transfers.removeAll { !$0.isActive }
        postChange()
        // A cleared failure won't be retried, so let go of anything it held open.
        abandon(cleared)
    }

    /// Releases whatever failed uploads were holding open for a retry — S3 multipart
    /// uploads keep costing money until aborted. Awaitable so quitting can wait
    /// (briefly) for it.
    func abandon(_ items: [TransferItem]) {
        for item in items where item.direction.writes && item.state != .completed {
            let (resume, key, container, provider) = (item.uploadResume, item.key, item.container, item.provider)
            pendingAbandons.append(Task { await provider.abandonUpload(resume, key: key, in: container) })
        }
    }

    /// Whether quitting has anything to tidy up on the service.
    var hasUnfinishedUploads: Bool {
        transfers.contains { $0.direction.writes && $0.state != .completed }
    }

    /// For quitting: stops what's running (whose own cancellation aborts its
    /// multipart upload), abandons failed uploads nobody can retry now, and waits up
    /// to `timeout` for those requests to go out. A process that just exits leaves
    /// S3 multipart uploads open, billing for their parts.
    func shutDown(timeout: Duration) async {
        let running = transfers.filter(\.isActive)
        cancelAll()
        abandon(transfers.filter { !$0.isActive })
        let waits = pendingAbandons + running.compactMap(\.task)
        pendingAbandons = []
        // Not a task group: a group waits for all its children before returning, and
        // waiting on another task can't be cancelled, so one stuck transfer would hold
        // up quitting however short the timeout.
        let (finished, signal) = AsyncStream<Void>.makeStream()
        Task { for task in waits { await task.value }; signal.finish() }
        Task { try? await Task.sleep(for: timeout); signal.finish() }
        for await _ in finished {}
    }

    private var pendingAbandons: [Task<Void, Never>] = []

    // MARK: - Aggregate state (for the toolbar ring)

    var hasActive: Bool { transfers.contains { $0.isActive } }
    var activeCount: Int { transfers.filter { $0.isActive }.count }
    /// Whether anything in the list could still be retried.
    var hasFailed: Bool { transfers.contains { if case .failed = $0.state { true } else { false } } }

    /// Everything transferred since the queue was last idle. Progress is measured over
    /// this rather than over what's still going: a finished file dropping out of the sum
    /// took its bytes with it, and the ring jumped backwards.
    private var batch = Set<UUID>()

    private func joinBatch(_ item: TransferItem) {
        if !hasActive { batch = [] }
        batch.insert(item.id)
    }

    /// Failed and cancelled transfers don't count: they aren't going to get any further.
    var aggregateFraction: Double {
        let counted = transfers.filter { batch.contains($0.id) && ($0.isActive || $0.state == .completed) }
        let total = counted.reduce(Int64(0)) { $0 + $1.byteCount }
        guard total > 0 else { return 0 }
        let sent = counted.reduce(Int64(0)) { $0 + ($1.state == .completed ? $1.byteCount : $1.bytesTransferred) }
        return Double(sent) / Double(total)
    }

    // MARK: - Driving

    private func startEligible() {
        guard !isBatching else { return }
        for serverSide in [false, true] {
            let lane = transfers.filter { $0.isActive && $0.isServerSide == serverSide }
            let free = (serverSide ? maxServerSide : maxConcurrent) - lane.count { $0.state == .running }
            guard free > 0 else { continue }
            for item in lane.reversed().lazy.filter({ $0.state == .queued }).prefix(free) { start(item) }
        }
    }

    private func start(_ item: TransferItem) {
        item.state = .running
        item.rate.reset()
        // Not reset to zero: a retry that resumes part-way starts its bar where the
        // last attempt got to, and the first progress callback sets it exactly.
        postChange()

        let id = item.id
        let total = item.byteCount

        item.task = Task { [weak self] in
            // The service's own expected-total is ignored in favour of the size we
            // already know: a download response may omit Content-Length (-1), and the
            // staged upload path reports offsets against the whole file, not the block.
            let progress: @Sendable (Int64, Int64) -> Void = { sent, _ in
                Task { @MainActor in self?.updateProgress(id: id, sent: sent, total: total) }
            }

            var failure: Error?
            do {
                switch item.direction {
                case .upload:
                    guard let plan = item.plan else { throw StorageProviderError.notImplemented }
                    try await item.provider.upload(
                        from: item.localURL,
                        toKey: item.key,
                        in: item.container,
                        contentType: item.contentType,
                        plan: plan,
                        resume: item.uploadResume,
                        onProgress: progress
                    )
                case .download:
                    let landing = try DownloadLanding(for: item.localURL)
                    defer { landing.discard() }
                    try await item.provider.download(
                        fromKey: item.key,
                        in: item.container,
                        to: landing.stagedURL,
                        resume: item.downloadResume,
                        onProgress: progress
                    )
                    // The item's own path is its to use, not something to avoid.
                    let claimed = (self?.claimedDownloadPaths ?? [])
                        .subtracting([item.localURL.standardizedFileURL.path])
                    item.landed(at: try landing.place(replacing: item.replacesExisting, avoiding: claimed))
                case .copy:
                    guard let copier = item.copier else { throw StorageProviderError.notImplemented }
                    let original: ObjectMetadata
                    if let copied = item.copiedOriginal {
                        original = copied
                    } else {
                        original = try await copier.copy(upload: item.uploadResume, download: item.downloadResume, onProgress: progress)
                        item.copiedOriginal = original
                    }
                    if copier.removesOriginal { try await copier.removeOriginal(original) }
                }
                item.bytesTransferred = item.byteCount
                item.state = .completed
            } catch is CancellationError {
                item.state = .cancelled
                failure = CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                item.state = .cancelled
                failure = error
            } catch {
                item.state = .failed(StorageErrorText.summary(for: error, kind: item.provider.kind))
                failure = error
            }

            item.finish(failure)

            self?.postChange()
            self?.startEligible()
        }
    }

    private func updateProgress(id: UUID, sent: Int64, total: Int64) {
        guard let item = transfers.first(where: { $0.id == id }), item.state == .running else { return }
        item.bytesTransferred = min(max(sent, 0), total)
        item.rate.record(item.bytesTransferred)
        postProgress()
    }

    // MARK: - Notifications

    private func postChange() {
        guard !isBatching else { return }
        NotificationCenter.default.post(name: .transferQueueDidChange, object: self)
    }

    /// Coalesce high-frequency byte callbacks into ~12 Hz UI updates.
    private func postProgress() {
        guard !progressPostScheduled else { return }
        progressPostScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.progressPostScheduled = false
            NotificationCenter.default.post(name: .transferQueueProgress, object: self)
        }
    }
}
