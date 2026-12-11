import FoundationModelsACP
import FoundationModelsExtras
import Synchronization
import Testing

@testable import FoundationModelsACPClient

// `Task.cancel()` holds the lock of the task while it runs the
// `onTermination` of the stream that the task reads. A handler that resumes or
// cancels another task there takes the lock of that task too, and two such
// cancels can wait for each other for ever. Thus each handler of this package
// that has work for another task gives it to a scheduler.
//
// Each test holds the work that the handler gives, and shows that the handler
// itself did none of it. No test uses a clock or a sleep.

/// Holds the work that a handler gives away, until the test runs it.
private final class DeferredWork: Sendable {
    /// The work that did not run.
    private let waiting = Mutex<[@Sendable () -> Void]>([])

    /// The count of the pieces of work that did not run.
    var count: Int {
        waiting.withLock { $0.count }
    }

    /// Keeps `work` for a later ``run()``.
    ///
    /// - Parameter work: The work.
    func add(_ work: @escaping @Sendable () -> Void) {
        waiting.withLock { $0.append(work) }
    }

    /// Runs the work that waits.
    func run() {
        let work = waiting.withLock { waiting in
            defer { waiting = [] }
            return waiting
        }
        for item in work { item() }
    }
}

/// A stub handler whose subscription gives one event, stays open, and tells
/// when it terminates.
private final class OpenSubscriptionStubHandler: SAHGraphQLStubHandler {
    /// Gets one element when the subscription stream terminates.
    let terminations: AsyncStream<Void>

    /// The continuation of ``terminations``.
    private let terminationContinuation: AsyncStream<Void>.Continuation

    /// Whether the subscription stream terminated.
    private let terminated = Mutex(false)

    /// Whether the subscription stream terminated.
    var isTerminated: Bool {
        terminated.withLock { $0 }
    }

    init() {
        (terminations, terminationContinuation) = AsyncStream<Void>.makeStream()
    }

    func execute(_ request: SAHGraphQLClient.Request) async throws -> JSONValue {
        throw SAHGraphQLError.connectionClosed
    }

    func subscribe(_ request: SAHGraphQLClient.Request) -> AsyncThrowingStream<JSONValue, any Error> {
        let (stream, continuation) = AsyncThrowingStream<JSONValue, any Error>.makeStream()
        continuation.onTermination = { [weak self] _ in
            self?.terminated.withLock { $0 = true }
            self?.terminationContinuation.yield()
        }
        continuation.yield(.object(["data": .null]))
        return stream
    }

    func endpoints() async throws -> [SAHGraphQLClient.Endpoint] {
        []
    }
}

@Suite("A cancel of a stream reader does no work on another task itself")
struct StreamCancelHandlerTests {
    /// The cancel of the reader of the agent output does not kill, reap or
    /// resume the callers that wait for the exit. The work that it gives away
    /// does.
    @Test func theCancelOfTheAgentOutputReaderDoesNoTeardownItself() async throws {
        let deferred = DeferredWork()
        let child = try AgentProcess(
            command: StdioChild.idleCommand,
            arguments: [StdioChild.idleSeconds],
            registry: ProcessRegistry(),
            afterCancel: { deferred.add($0) }
        )
        defer { child.shutdown() }
        let pid = try #require(child.processIdentifier)
        let bytes = child.transport.bytes
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let reader = Task {
            startedContinuation.finish()
            for try await _ in bytes {}
        }
        for await _ in started {}

        reader.cancel()
        _ = await reader.result

        #expect(child.processIdentifier == pid)
        #expect(child.exitStatus == nil)
        #expect(deferred.count == 1)

        deferred.run()

        #expect(child.processIdentifier == nil)
        #expect(child.exitStatus != nil)
        #expect(!StdioChild.isInProcessTable(pid: pid))
    }

    /// The cancel of the reader of an endpoint subscription does not cancel
    /// the task that forwards the events. The work that it gives away does,
    /// and then the subscription of the client ends.
    @Test func theCancelOfAnEndpointSubscriptionReaderCancelsNoTaskItself() async throws {
        let deferred = DeferredWork()
        let handler = OpenSubscriptionStubHandler()
        let endpoint = try SAHGraphQLEndpoint(
            SAHGraphQLClient.Endpoint(name: "settings", version: "1", scope: .server, schema: "type Query { x: Int }"),
            sessionId: nil,
            client: SAHGraphQLClient(stub: handler),
            afterCancel: { deferred.add($0) }
        )
        let stream = try await endpoint.subscribe(
            query: "subscription { changes }", variables: [:], operationName: nil, viewer: nil)
        let (events, eventContinuation) = AsyncStream<Void>.makeStream()
        let reader = Task {
            for try await _ in stream {
                eventContinuation.yield()
            }
        }
        var eventIterator = events.makeAsyncIterator()
        #expect(await eventIterator.next() != nil)

        reader.cancel()
        _ = await reader.result

        #expect(!handler.isTerminated)
        #expect(deferred.count == 1)

        deferred.run()

        var terminations = handler.terminations.makeAsyncIterator()
        #expect(await terminations.next() != nil)
    }
}
