extension Task where Failure == any Error {
    /// The result of the task, unless the calling task is cancelled first.
    ///
    /// ``Task/value`` keeps a cancelled caller waiting until the task ends.
    /// This value throws `CancellationError` to that caller at once, and the
    /// task goes on: its other readers still get its result.
    ///
    /// Reading it throws the error of the task, or `CancellationError` when
    /// the calling task is cancelled before the task ends.
    var valueUnlessCancelled: Success {
        get async throws {
            // A cancel of its reader ends a stream, and does not end a wait
            // for a task.
            let (values, continuation) = AsyncThrowingStream<Success, any Error>.makeStream()
            Task<Void, Never> {
                do {
                    continuation.yield(try await value)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            for try await value in values {
                return value
            }
            // In `Task`, the bare name is its static method.
            throw _Concurrency.CancellationError()
        }
    }
}
