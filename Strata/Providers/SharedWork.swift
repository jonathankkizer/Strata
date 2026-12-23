import Foundation

extension Task where Failure == any Error {
    /// The task's result, without tying the caller to it: a caller that is cancelled
    /// gets `CancellationError` straight away, and the task carries on for whoever else
    /// is waiting. Plain `value` waits however long the task takes.
    var valueUnlessCancelled: Success {
        get async throws {
            let (results, continuation) = AsyncThrowingStream<Success, any Error>.makeStream()
            Task<Void, Never> {
                do {
                    continuation.yield(try await self.value)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            for try await result in results { return result }
            throw _Concurrency.CancellationError()
        }
    }
}
