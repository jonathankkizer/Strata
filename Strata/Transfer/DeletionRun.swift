import Foundation

/// Executes a `DeletionPlan` against a provider.
///
/// Keys go in batches of whatever size the provider takes: a few hundred to a request on
/// S3, one on Azure, which has no batch delete worth the complexity. Either way the
/// provider says which keys failed, and progress counts keys rather than requests.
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
        let size = max(1, provider.deletionBatchSize)
        for chunk in plan.batches.flatMap({ $0.chunked(into: size).chunked(into: Self.concurrency) }) {
            if Task.isCancelled { break }

            let (chunkFailures, done) = await withTaskGroup(of: Outcome.self) { group in
                for keys in chunk {
                    group.addTask {
                        do {
                            let refused = try await provider.delete(keys: keys, in: container)
                            return .finished(keys.count, refused.map { describe($0.key, $0.value) }.sorted { $0.key < $1.key })
                        } catch where Self.isCancellation(error) {
                            // Stop was pressed. Not a failure, and not known to be gone.
                            return .stopped
                        } catch {
                            return .finished(keys.count, keys.map { describe($0, error) })
                        }
                    }
                }
                var collected: [DeletionFailure] = []
                var done = 0
                for await outcome in group {
                    switch outcome {
                    case .finished(let count, let failures): done += count; collected += failures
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
        case stopped
        /// How many keys were dealt with, and those that couldn't be deleted.
        case finished(Int, [DeletionFailure])
    }

    private func describe(_ key: String, _ error: any Error) -> DeletionFailure {
        DeletionFailure(key: key, message: StorageErrorText.summary(for: error, kind: provider.kind))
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
