import Foundation

/// Reports how much of one request's body has gone out. `didSendBodyData` is a
/// *task*-delegate method and does work on a shared session, unlike the download side:
/// see `DownloadSession` for why downloads need their own session.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onSent: @Sendable (Int64) -> Void

    init(onSent: @escaping @Sendable (Int64) -> Void) { self.onSent = onSent }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onSent(totalBytesSent)
    }
}

/// Sends a file as numbered chunks, a few at a time: S3's parts and Azure's blocks.
///
/// One at a time, every chunk waits for the last one's reply, and on a link with any
/// distance to it that wait is most of the upload.
struct ChunkedUpload: Sendable {
    let fileURL: URL
    let fileSize: Int64
    let chunkSize: Int
    let parallelism: Int

    static let defaultParallelism = 4
    /// Each chunk being sent is held in memory. A file of terabytes needs chunks of
    /// hundreds of megabytes, and four of those at once would be a gigabyte.
    static let memoryLimit = 128 * 1024 * 1024

    init(fileURL: URL, fileSize: Int64, chunkSize: Int, parallelism: Int = defaultParallelism) {
        self.fileURL = fileURL
        self.fileSize = fileSize
        self.chunkSize = chunkSize
        self.parallelism = max(1, min(parallelism, Self.memoryLimit / max(chunkSize, 1)))
    }

    var chunkCount: Int { Int((fileSize + Int64(chunkSize) - 1) / Int64(chunkSize)) }

    private func length(of index: Int) -> Int64 {
        min(Int64(chunkSize), fileSize - Int64(index) * Int64(chunkSize))
    }

    /// Calls `send` with each chunk that `isSent` doesn't already cover. The first
    /// failure stops the others and is thrown once they have all come to rest, so
    /// nothing is still going out when the caller cleans up.
    ///
    /// Throws `sourceChanged` when the file turns out shorter than it was.
    func run(
        isSent: (Int) -> Bool,
        onProgress: (@Sendable (Int64, Int64) -> Void)?,
        send: @escaping @Sendable (Int, Data, (any URLSessionTaskDelegate)?) async throws -> Void
    ) async throws {
        let waiting = (0..<chunkCount).filter { !isSent($0) }
        let progress = Progress(alreadySent: fileSize - waiting.reduce(0) { $0 + length(of: $1) }, total: fileSize, report: onProgress)
        progress.start()

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (position, index) in waiting.enumerated() {
                if position >= parallelism { try await group.next() }
                try Task.checkCancellation()
                try handle.seek(toOffset: UInt64(index) * UInt64(chunkSize))
                let chunk = try handle.read(upToCount: chunkSize) ?? Data()
                guard Int64(chunk.count) == length(of: index) else { throw StorageProviderError.sourceChanged }
                group.addTask {
                    let delegate = onProgress.map { _ in UploadProgressDelegate { progress.update(index, sent: $0) } }
                    try await send(index, chunk, delegate)
                    progress.update(index, sent: Int64(chunk.count))
                }
            }
            try await group.waitForAll()
        }
    }

    /// Adds up chunks that are moving at the same time. Reported while holding the lock,
    /// or two chunks could report out of order and the bar would step backwards.
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: Int64
        private var byChunk: [Int: Int64] = [:]
        private let total: Int64
        private let report: (@Sendable (Int64, Int64) -> Void)?

        init(alreadySent: Int64, total: Int64, report: (@Sendable (Int64, Int64) -> Void)?) {
            sent = alreadySent
            self.total = total
            self.report = report
        }

        func start() { lock.withLock { if sent > 0 { report?(sent, total) } } }

        func update(_ index: Int, sent bytes: Int64) {
            lock.withLock {
                sent += bytes - (byChunk[index] ?? 0)
                byChunk[index] = bytes
                report?(sent, total)
            }
        }
    }
}
