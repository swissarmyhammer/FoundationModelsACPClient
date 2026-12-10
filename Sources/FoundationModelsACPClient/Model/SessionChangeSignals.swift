import FoundationModelsACP

/// The changes of a subscription as signals to load the lists again.
///
/// A signal carries no data: it tells that something changed since the last
/// load started. One load reads each change that came before it, so the
/// signals that come while the reader is busy collapse into one.
struct SessionChangeSignals {
    /// The number of signals that wait for the reader. One load after the
    /// last change reads each earlier change, so a second waiting signal
    /// would only load the same lists again.
    private static let waitingSignalCount = 1

    /// The signals. The stream ends as the stream of the changes ends: it
    /// finishes, or it throws the same error.
    let stream: AsyncThrowingStream<Void, any Error>

    /// The task that reads the changes into ``stream``. A cancel of it stops
    /// the read of the changes.
    let relay: Task<Void, Never>

    /// Starts to read the changes.
    ///
    /// - Parameter changes: The results of the subscription.
    init(of changes: AsyncThrowingStream<JSONValue, any Error>) {
        let (stream, continuation) = AsyncThrowingStream<Void, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.waitingSignalCount))
        self.stream = stream
        relay = Task {
            do {
                for try await _ in changes {
                    continuation.yield()
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}
