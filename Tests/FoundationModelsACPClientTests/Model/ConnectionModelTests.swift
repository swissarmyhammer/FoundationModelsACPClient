import Foundation
import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of the base of `ConnectionModel`: the connection state, the
// registry of open sessions, the close of each open session when the
// connection closes, the disconnect that the host starts, and the cadence and
// clock that each session model of the connection gets.
//
// `InMemoryTransport.pair()` gives the real ACP wire. A `close()` on the agent
// end finishes the byte stream of the client end, which is the end of input
// of a dead agent. `FailingTransport` gives a byte stream that throws.
// `EndRecordingTransport` records the end of its byte stream.

/// The error that the failing byte stream throws.
private struct ByteStreamFailure: Error, Equatable {}

/// The step, in milliseconds, between the last instant before the flush
/// deadline and the deadline.
private let clockStepMilliseconds = 1

/// The step between the last instant before the flush deadline and the
/// deadline.
private let clockStep: Duration = .milliseconds(clockStepMilliseconds)

/// The id of a third session, for the tests of the order of the open
/// sessions.
private let thirdTestSession = SessionId(rawValue: "session-3")

/// Three session ids, in the order that the order tests register them.
private let threeSessionIds = [testSession, otherTestSession, thirdTestSession]

extension ConnectionModel {
    /// Makes one session model for each id, and registers each model, in
    /// order.
    ///
    /// - Parameter sessionIds: The id of each session to register.
    /// - Returns: The registered models, in registration order.
    fileprivate func registerSessions(_ sessionIds: [SessionId]) -> [SessionModel] {
        let sessions = sessionIds.map { sessionId in
            makeSessionModel(sessionId: sessionId, requestSender: FakeSessionRequestSender())
        }
        for session in sessions {
            register(session)
        }
        return sessions
    }
}

extension ConnectionState {
    /// The error of a failed state, or `nil` for each other state.
    fileprivate var failure: (any Error)? {
        guard case .failed(let error) = self else { return nil }
        return error
    }
}

/// A transport whose byte stream fails when the test calls ``fail(with:)``.
///
/// A write goes nowhere: the tests of this file send no request.
private struct FailingTransport: ACPTransport {
    /// The incoming bytes. No chunk arrives; the stream ends only with the
    /// failure.
    let bytes: AsyncThrowingStream<Data, any Error>

    /// The continuation of ``bytes``.
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    /// Makes a transport whose byte stream is open.
    init() {
        (bytes, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
    }

    /// Ends the byte stream with an error.
    ///
    /// - Parameter error: The error that the byte stream throws.
    func fail(with error: any Error) {
        continuation.finish(throwing: error)
    }

    /// Drops the bytes.
    ///
    /// - Parameter data: The bytes to send.
    func write(_ data: Data) async throws {}
}

/// A transport that records the end of its byte stream.
///
/// The connection stops its read of ``bytes`` when it closes. That stop ends
/// the stream, as the end of the stream of an `AgentProcess` transport ends
/// the agent process. A write goes nowhere.
private struct EndRecordingTransport: ACPTransport {
    /// The incoming bytes. No chunk arrives.
    let bytes: AsyncThrowingStream<Data, any Error>

    /// One item for each end of ``bytes``.
    private let ends = ThreadSafeBuffer<Bool>()

    /// Whether the byte stream ended.
    var hasEnded: Bool {
        !ends.elements.isEmpty
    }

    /// Makes a transport whose byte stream is open.
    init() {
        let (bytes, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        self.bytes = bytes
        continuation.onTermination = { [ends] _ in ends.append(true) }
    }

    /// Drops the bytes.
    ///
    /// - Parameter data: The bytes to send.
    func write(_ data: Data) async throws {}
}

/// Records the connection states that a test reads at given times.
@MainActor
private final class StateRecorder {
    /// The recorded states, in the order of the reads.
    private(set) var states: [ConnectionState] = []

    /// Records one state.
    ///
    /// - Parameter state: The state to record.
    func record(_ state: ConnectionState) {
        states.append(state)
    }
}

/// A `Client` that answers each permission request with the "allow" option
/// and forwards each other call to the client that it wraps.
///
/// The tests use it to prove which `Client` the connection serves.
private struct AllowingClient: Client {
    /// The client that this wrapper stands in front of.
    let inner: any Client

    func sessionUpdate(_ notification: UpdateSessionNotification) async {
        await inner.sessionUpdate(notification)
    }

    func requestPermission(_ params: RequestPermissionRequest) async throws -> RequestPermissionResponse {
        RequestPermissionResponse(
            outcome: .selected(SelectedPermissionOutcome(optionId: SessionModelFixtures.allowOption.optionId))
        )
    }

    func createElicitation(_ params: CreateElicitationRequest) async throws -> CreateElicitationResponse {
        try await inner.createElicitation(params)
    }

    func elicitationComplete(_ notification: CompleteElicitationNotification) async {
        await inner.elicitationComplete(notification)
    }
}

/// The connection model tests, in one suite so that `swift test --filter
/// ConnectionModelTests` selects them.
@MainActor
@Suite
struct ConnectionModelTests {
    /// The working directory of the session that a test opens over the wire.
    private let workingDirectory = AbsolutePath(rawValue: "/")

    /// Makes the agent side of a pair: a stub agent over `agentEnd`.
    ///
    /// - Parameter agentEnd: The agent end of the pair.
    /// - Returns: The agent-side connection.
    private func makeAgentConnection(over agentEnd: InMemoryTransport) async -> AgentSideConnection {
        await AgentSideConnection(stream: agentEnd, requestTimeLimit: inProcessRequestTimeLimit) { connection in
            ScriptedStubAgent(connection: connection, session: testSession, script: [])
        }
    }

    // MARK: - State

    @Test func aNewModelIsDisconnected() {
        #expect(ConnectionModel().state == .disconnected)
    }

    @Test func connectIsConnectingWhileItMakesTheConnection() async {
        let model = ConnectionModel()
        let recorder = StateRecorder()
        let (clientEnd, _) = InMemoryTransport.pair()

        _ = await model.connect(
            over: clientEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { [model, recorder] router in
            recorder.record(model.state)
            return router
        }
        defer { await model.disconnectAtEnd() }

        #expect(recorder.states == [.connecting])
    }

    @Test func connectIsConnectedWhenItReturns() async {
        let model = ConnectionModel()
        let (clientEnd, _) = InMemoryTransport.pair()

        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }

        #expect(model.state == .connected)
    }

    @Test func theEndOfInputOfTheAgentDisconnects() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }

        agentEnd.close()

        // A failed state is the close with the wrong reason.
        try await waitUntil { model.state == .disconnected } orFailWhen: { model.state.failure != nil }
    }

    @Test func aCloseByTheHostDisconnects() async throws {
        let model = ConnectionModel()
        let (clientEnd, _) = InMemoryTransport.pair()
        let connection = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }

        await connection.close()

        // A failed state is the close with the wrong reason.
        try await waitUntil { model.state == .disconnected } orFailWhen: { model.state.failure != nil }
    }

    @Test func aFailedByteStreamFailsWithItsError() async throws {
        let model = ConnectionModel()
        let transport = FailingTransport()
        _ = await model.connect(over: transport, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }

        transport.fail(with: ByteStreamFailure())

        // A disconnected state is the close with the wrong reason.
        try await waitUntil { model.state == .failed(ByteStreamFailure()) } orFailWhen: { model.state == .disconnected }
        #expect(model.state.failure is ByteStreamFailure)
    }

    @Test func twoFailedStatesAreEqualForEachError() {
        struct OtherFailure: Error {}

        #expect(ConnectionState.failed(ByteStreamFailure()) == .failed(OtherFailure()))
        #expect(ConnectionState.failed(ByteStreamFailure()) != .disconnected)
    }

    // MARK: - Client

    @Test func theConnectionServesTheRouterThatAnswersCancelled() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await makeAgentConnection(over: agentEnd)
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }

        let response = try await agentConnection.requestPermission(SessionModelFixtures.permissionRequest())

        #expect(response.outcome == .cancelled(CancelledPermissionOutcome()))
    }

    @Test func theConnectionServesTheClientThatTheWrapReturns() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await makeAgentConnection(over: agentEnd)
        _ = await model.connect(
            over: clientEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { router in AllowingClient(inner: router) }
        defer { await model.disconnectAtEnd() }

        let response = try await agentConnection.requestPermission(SessionModelFixtures.permissionRequest())

        #expect(response.outcome == .selected(SelectedPermissionOutcome(optionId: SessionModelFixtures.allowOption.optionId)))
    }

    // MARK: - Open sessions

    @Test func aRegisteredSessionIsOpen() {
        let model = ConnectionModel()
        let session = SessionModelFixtures.immediateModel()

        model.register(session)

        #expect(model.session(for: testSession) === session)
        #expect(model.openSessions.map(\.id) == [testSession])
    }

    @Test func aSessionModelIsIdentifiedByItsSessionId() {
        let session = SessionModelFixtures.immediateModel()

        #expect(session.id == session.sessionId)
    }

    @Test func theOpenSessionsAreInRegistrationOrder() {
        let model = ConnectionModel()

        let registered = model.registerSessions(threeSessionIds)

        #expect(model.openSessions.map(\.id) == threeSessionIds)
        #expect(model.openSessions.identities == registered.identities)
    }

    @Test func aSecondRegisterOfAnIdReplacesTheModelInItsPosition() {
        let model = ConnectionModel()
        let registered = model.registerSessions(threeSessionIds)
        let replacement = model.makeSessionModel(sessionId: otherTestSession, requestSender: FakeSessionRequestSender())

        model.register(replacement)

        #expect(model.openSessions.map(\.id) == threeSessionIds)
        #expect(model.openSessions.identities == [registered[0], replacement, registered[2]].identities)
        #expect(model.session(for: otherTestSession) === replacement)
    }

    @Test func unregisterKeepsTheOrderOfTheOtherSessions() {
        let model = ConnectionModel()
        let registered = model.registerSessions(threeSessionIds)

        model.unregister(otherTestSession)

        #expect(model.openSessions.identities == [registered[0], registered[2]].identities)
        #expect(model.session(for: otherTestSession) == nil)
        #expect(model.session(for: thirdTestSession) === registered[2])
    }

    @Test func aRegisterAfterAnUnregisterReplacesTheModelInItsNewPosition() {
        let model = ConnectionModel()
        let registered = model.registerSessions(threeSessionIds)
        model.unregister(testSession)
        let replacement = model.makeSessionModel(sessionId: thirdTestSession, requestSender: FakeSessionRequestSender())

        model.register(replacement)

        #expect(model.openSessions.identities == [registered[1], replacement].identities)
    }

    @Test func anUnregisteredSessionIsNotOpen() {
        let model = ConnectionModel()
        model.register(SessionModelFixtures.immediateModel())

        model.unregister(testSession)

        #expect(model.session(for: testSession) == nil)
        #expect(model.openSessions.isEmpty)
    }

    @Test func aDisconnectClosesEachOpenSessionAndCancelsItsPendingPermission() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let session = SessionModelFixtures.immediateModel()
        model.register(session)
        let permission = SessionModelFixtures.startPermission(on: session)

        agentEnd.close()

        try await waitUntil { model.state == .disconnected } orFailWhen: { model.state.failure != nil }
        #expect(session.isClosed)
        #expect(model.openSessions.isEmpty)
        // A pending permission that stays is a request that is not cancelled,
        // so the test fails here and does not wait for the task.
        try #require(session.pendingPermissions.isEmpty)
        let response = await permission.value
        #expect(response.outcome == .cancelled(CancelledPermissionOutcome()))
    }

    @Test func aDisconnectFlushesTheBufferedChunksOfEachOpenSession() async throws {
        let model = ConnectionModel(coalescingCadence: SessionModelFixtures.bufferedCadence, clock: ManualClock())
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let first = model.makeSessionModel(sessionId: testSession, requestSender: FakeSessionRequestSender())
        let second = model.makeSessionModel(sessionId: otherTestSession, requestSender: FakeSessionRequestSender())
        model.register(first)
        model.register(second)
        first.apply(agentChunk(text: "left open"))
        second.apply(agentChunk(text: "also open", message: "agent-2"))
        // The manual clock never moves, so only the disconnect can flush.
        try #require(first.transcript.isEmpty && second.transcript.isEmpty)

        agentEnd.close()

        try await waitUntil { model.state == .disconnected } orFailWhen: { model.state.failure != nil }
        #expect(try #require(first.transcript.first?.agentMessage).content.joinedText == "left open")
        #expect(try #require(second.transcript.first?.agentMessage).content.joinedText == "also open")
    }

    @Test func aDisconnectCancelsEachSessionScopedElicitation() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let session = SessionModelFixtures.immediateModel()
        model.register(session)
        let request = ElicitationFixtures.formRequest(scope: .session(ElicitationFixtures.sessionScope))
        let elicitation = Task { await session.awaitElicitation(request) }
        // The task adds the elicitation. When the task ends first, the
        // elicitation never comes.
        let end = TaskEnd(of: elicitation)
        try await waitUntil { !session.pendingElicitations.isEmpty } orFailWhen: { end.hasEnded }

        agentEnd.close()

        try await waitUntil { model.state == .disconnected } orFailWhen: { model.state.failure != nil }
        // A pending elicitation that stays is a request that is not
        // cancelled, so the test fails here and does not wait for the task.
        try #require(session.pendingElicitations.isEmpty)
        #expect(await elicitation.value == ElicitationResponseWire.cancelResponse)
    }

    @Test func aFailureClosesEachOpenSession() async throws {
        let model = ConnectionModel()
        let transport = FailingTransport()
        _ = await model.connect(over: transport, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let session = SessionModelFixtures.immediateModel()
        model.register(session)

        transport.fail(with: ByteStreamFailure())

        // A disconnected state is the close with the wrong reason.
        try await waitUntil { model.state == .failed(ByteStreamFailure()) } orFailWhen: { model.state == .disconnected }
        #expect(session.isClosed)
        #expect(model.openSessions.isEmpty)
    }

    // MARK: - Disconnect

    @Test func disconnectSetsDisconnectedAndClosesOpenSessions() async throws {
        let connected = await ConnectedModel()
        // The disconnect of the body is the behavior under test. This one
        // closes the connection also when the body throws first.
        defer { await connected.model.disconnectAtEnd() }
        try await connected.initialize()
        let session = try await connected.model.newSession(NewSessionRequest(cwd: workingDirectory))

        await connected.model.disconnectAtEnd()

        // The call returns only after the close, so the state is final at once.
        #expect(connected.model.state == .disconnected)
        #expect(connected.model.openSessions.isEmpty)
        #expect(session.isClosed)
    }

    @Test func disconnectCancelsPendingPermissions() async throws {
        let connected = await ConnectedModel()
        // The disconnect of the body is the behavior under test. This one
        // closes the connection also when the body throws first.
        defer { await connected.model.disconnectAtEnd() }
        try await connected.initialize()
        let session = try await connected.model.newSession(NewSessionRequest(cwd: workingDirectory))
        let permission = SessionModelFixtures.startPermission(on: session)

        await connected.model.disconnectAtEnd()

        // A pending permission that stays is a request that is not cancelled,
        // so the test fails here and does not wait for the task.
        try #require(session.pendingPermissions.isEmpty)
        #expect(await permission.value.outcome == .cancelled(CancelledPermissionOutcome()))
    }

    @Test func disconnectClosesTheTransport() async throws {
        let model = ConnectionModel()
        let transport = EndRecordingTransport()
        _ = await model.connect(over: transport, requestTimeLimit: inProcessRequestTimeLimit)

        await model.disconnectAtEnd()

        // The read of the bytes stops in a task of the connection, so the
        // end can come a short time after the close. The model is already
        // disconnected, and the test cannot see that read task, so no event
        // tells that the end will never come.
        try await waitUntil({ transport.hasEnded }, orFailWhen: noFailureEvent)
        #expect(model.state == .disconnected)
    }

    @Test func disconnectEndsAnInProcessAgent() async throws {
        let model = ConnectionModel()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await makeAgentConnection(over: agentEnd)
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)

        await model.disconnectAtEnd()

        // The stop of the client read ends the byte stream of the agent end.
        // Without that end, this wait never ends.
        #expect(try await agentConnection.closed.isEndOfInput)
    }

    @Test func disconnectTwiceOrWithNoConnectionChangesNothing() async {
        let unconnected = ConnectionModel()
        let unconnectedSession = SessionModelFixtures.immediateModel()
        unconnected.register(unconnectedSession)
        let connected = await ConnectedModel()
        // The disconnects of the body are the behavior under test. This one
        // closes the connection also when the body throws first.
        defer { await connected.model.disconnectAtEnd() }
        await connected.model.disconnectAtEnd()
        let laterSession = SessionModelFixtures.immediateModel()
        connected.model.register(laterSession)

        await unconnected.disconnectAtEnd()
        await connected.model.disconnectAtEnd()

        #expect(unconnected.state == .disconnected)
        #expect(unconnected.session(for: testSession) === unconnectedSession)
        #expect(!unconnectedSession.isClosed)
        #expect(connected.model.state == .disconnected)
        #expect(connected.model.session(for: testSession) === laterSession)
        #expect(!laterSession.isClosed)
    }

    @Test func connectAfterDisconnectWorks() async throws {
        let connected = await ConnectedModel()
        // This closes the second connection, also when the body throws.
        defer { await connected.model.disconnectAtEnd() }
        try await connected.initialize()
        await connected.model.disconnectAtEnd()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await makeAgentConnection(over: agentEnd)

        _ = await connected.model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        let response = try await connected.model.initialize(makeInitializeRequest())

        #expect(connected.model.state == .connected)
        #expect(connected.model.initializeResponse == response)
        // The test holds the agent end of the new pair until here.
        withExtendedLifetime(agentConnection) {}
    }

    // MARK: - Session models

    @Test func aSessionModelOfTheConnectionUsesItsCadenceAndClock() async throws {
        let clock = ManualClock()
        let model = ConnectionModel(coalescingCadence: SessionModelFixtures.bufferedCadence, clock: clock)
        let session = model.makeSessionModel(sessionId: testSession, requestSender: FakeSessionRequestSender())

        session.apply(agentChunk(text: "one"))
        // The model has no connection, and the flush task of the session is
        // not visible to the test. Thus no event tells that the flush will
        // never sleep on the clock.
        try await waitUntil({ clock.sleeperCount > 0 }, orFailWhen: noFailureEvent)
        clock.advance(by: SessionModelFixtures.bufferedCadence - clockStep)

        // The flush waits on the manual clock for the whole given cadence.
        #expect(clock.sleeperCount == 1)
        #expect(session.transcript.isEmpty)

        clock.advance(by: clockStep)
        // The flush task is not visible to the test, so no event tells that
        // the flush will never come after the advance of the clock.
        try await waitUntil({ !session.transcript.isEmpty }, orFailWhen: noFailureEvent)
        #expect(session.transcript.count == 1)
    }
}
