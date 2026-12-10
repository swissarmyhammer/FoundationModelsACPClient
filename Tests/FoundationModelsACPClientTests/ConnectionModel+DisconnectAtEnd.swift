import FoundationModelsACPClient
import Testing

extension ConnectionModel {
    /// Disconnects at the end of a test, also from a `defer`, which cannot
    /// throw.
    ///
    /// ``ConnectionModel/disconnect()`` throws only `CancellationError`, when
    /// the test task is cancelled before the close is complete. That is an
    /// issue of the test, so the call records it, and a cancelled test does
    /// not pass with its connection still open.
    func disconnectAtEnd() async {
        do {
            try await disconnect()
        } catch {
            Issue.record(error, "The disconnect at the end of the test did not complete")
        }
    }
}
