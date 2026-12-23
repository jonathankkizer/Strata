import Foundation

/// Executes a `DeletionPlan` against a provider.
///
/// Deletes go one key at a time with bounded concurrency rather than through a batch
/// API. S3's `DeleteObjects` would collapse a thousand keys into one request, but Azure
/// has no equivalent worth the complexity, and per-key requests buy two things that
/// matter more here than round trips: honest progress, and knowing exactly which keys
/// failed when some of them do.
struct DeletionRun: Sendable {

    let provider: any StorageProvider
    let container: StorageContainer
    let plan: DeletionPlan

    /// Enough to keep the connection busy without burying a rate-limited account.
    static let concurrency = 8

    /// Deletes every key in the plan, reporting the number finished as it goes.
    ///
    /// Failures are collected, not thrown: stopping at the first one in the middle of a
    /// folder would leave the user with no idea what did and didn't go. Cancellation is
    /// honoured between keys, so a Stop button takes effect without abandoning a request
    /// mid-flight.
    func run(onProgress: @Sendable @escaping (Int) -> Void) async -> [DeletionFailure] {
        var failures: [DeletionFailure] = []
        var finished = 0

        // Depth batch by depth batch, deepest first, so a hierarchical account's
        // directories are emptied before they are removed. Concurrency is bounded
        // *within* a batch — a parent is never in flight alongside its own children.
        for chunk in plan.batches.flatMap({ $0.chunked(into: Self.concurrency) }) {
            if Task.isCancelled { break }

            let (chunkFailures, done) = await withTaskGroup(of: Outcome.self) { group in
                for key in chunk {
                    group.addTask {
                        do {
                            try await provider.delete(key: key, in: container)
                            return .deleted
                        } catch where Self.isCancellation(error) {
                            // Stop was pressed. Not a failure, and not known to be gone.
                            return .stopped
                        } catch {
                            return .failed(DeletionFailure(
                                key: key,
                                message: StorageErrorText.summary(for: error, kind: provider.kind)
                            ))
                        }
                    }
                }
                var collected: [DeletionFailure] = []
                var done = 0
                for await outcome in group {
                    switch outcome {
                    case .deleted: done += 1
                    case .failed(let failure): done += 1; collected.append(failure)
                    case .stopped: break
                    }
                }
                return (collected, done)
            }

            failures.append(contentsOf: chunkFailures)
            finished += done
            onProgress(finished)
        }

        return failures
    }

    private enum Outcome: Sendable {
        case deleted, stopped
        case failed(DeletionFailure)
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

extension Array {
    /// Fixed-size slices, in order. Used to bound how many deletes are in flight while
    /// keeping the deepest-first ordering the plan established.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
