import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of `ModelClient`, the router that a `ConnectionModel` serves: each
// route of a permission request, an elicitation and an `elicitation/complete`
// to the open session models, and each fallback. A cancel of the turn sends
// the `cancelled` outcome of each pending permission request back to the
// agent.
//
// `InMemoryTransport.pair()` gives the real ACP wire, with a
// `ScriptedStubAgent` on the agent end. The test sends each request through
// the agent-side connection, so the answer crosses the wire back to the agent.
// The model logs to a test logger, so a test can count the warnings of the
// router.

/// A model that is connected over an in-memory pair to a scripted stub agent,
/// and that logs to a test logger.
@MainActor
private struct RoutedModel {
    /// The model under test.
    let model: ConnectionModel

    /// The agent-side connection. Each test sends its requests through it.
    let agentConnection: AgentSideConnection

    /// The messages that the model logged, in order.
    private let messages: ThreadSafeBuffer<String>

    /// The messages that the model logged, in order.
    var loggedMessages: [String] {
        messages.elements
    }

    /// Connects a new model to a new stub agent.
    init() async {
        let messages = ThreadSafeBuffer<String>()
        self.messages = messages
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        agentConnection = await AgentSideConnection(
            stream: agentEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { connection in
            ScriptedStubAgent(connection: connection, session: testSession, script: [])
        }
        model = ConnectionModel(logger: ACPLogger { messages.append($0) })
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
    }

    /// Makes the model of the test session and opens it.
    ///
    /// - Returns: The open session model.
    func openTestSession() -> SessionModel {
        let session = model.makeSessionModel(sessionId: testSession, requestSender: FakeSessionRequestSender())
        model.register(session)
        return session
    }

    /// Sends an elicitation from the agent, and waits until the session holds
    /// it as pending.
    ///
    /// - Parameters:
    ///   - request: The elicitation to send.
    ///   - session: The session model that must hold the elicitation.
    /// - Returns: The task of the agent's call.
    /// - Throws: ``WaitEndedOnFailure`` when the call of the agent ended
    ///   before the session held the elicitation.
    func startElicitation(
        _ request: CreateElicitationRequest,
        on session: SessionModel
    ) async throws -> Task<CreateElicitationResponse, any Error> {
        try await ElicitationFixtures.start(request, over: agentConnection) { !session.pendingElicitations.isEmpty }
    }
}

/// The router tests, in one suite so that `swift test --filter
/// ModelClientTests` selects them.
@MainActor
@Suite
struct ModelClientTests {
    /// The id of a session that no model holds.
    private let unknownSession = SessionId(rawValue: "session-unknown")

    /// The form values that the user gives to an accepted form elicitation.
    private let formContent: JSONValue = .object(["name": .string("orion")])

    /// The working directory of the session that a test opens over the wire.
    private let workingDirectory = AbsolutePath(rawValue: "/")

    // MARK: - Permission requests

    @Test func aPermissionRequestForAnOpenSessionLandsInItsModelAndTheChoiceReachesTheAgent() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let session = routed.openTestSession()
        let request = SessionModelFixtures.permissionRequest()

        let call = Task { [agentConnection = routed.agentConnection] in
            try await agentConnection.requestPermission(request)
        }
        // A call that ended before the session held the request was not routed
        // to the session, so its end is the failure event.
        let callEnd = TaskEnd(of: call)
        try await waitUntil { !session.pendingPermissions.isEmpty } orFailWhen: { callEnd.hasEnded }
        let pending = try #require(session.pendingPermissions.first)
        #expect(pending.request == request)
        await session.selectPermission(pending.id, option: SessionModelFixtures.allowOption.optionId)

        // The require stops the test before the await below, which would
        // suspend for ever when the permission stays pending.
        try #require(session.pendingPermissions.isEmpty)
        let response = try await call.value
        #expect(response.outcome == .selected(SelectedPermissionOutcome(optionId: SessionModelFixtures.allowOption.optionId)))
        #expect(routed.loggedMessages.isEmpty)
    }

    @Test func aPermissionRequestForAnUnknownSessionAnswersCancelledWithOneWarning() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let request = RequestPermissionRequest(
            options: [SessionModelFixtures.allowOption],
            sessionId: unknownSession,
            title: "Run the tool?"
        )

        let response = try await routed.agentConnection.requestPermission(request)

        #expect(response.outcome == .cancelled(CancelledPermissionOutcome()))
        #expect(routed.loggedMessages.count == 1)
    }

    @Test func cancelSendsTheCancelledOutcomeToTheAgent() async throws {
        let connected = await ConnectedModel { connection in
            ScriptedStubAgent(
                connection: connection,
                session: testSession,
                script: [],
                permissionRequest: SessionModelFixtures.permissionRequest()
            )
        }
        try await connected.initialize()
        let session = try await connected.model.newSession(NewSessionRequest(cwd: workingDirectory))
        let turn = Task { try await session.prompt([textBlock("Deploy the build.")]) }
        // A turn that ended, or a session that closed, before the request came
        // never holds the request.
        let turnEnd = TaskEnd(of: turn)
        try await waitUntil { !session.pendingPermissions.isEmpty } orFailWhen: {
            turnEnd.hasEnded || session.isClosed
        }

        try await session.cancel()

        // The require stops the test before the await below, which would
        // suspend for ever when the permission stays pending.
        try #require(session.pendingPermissions.isEmpty)
        // The stub agent answers the prompt only after the permission request
        // returned, so the outcome is in the record when the turn ends.
        _ = try await turn.value
        #expect(connected.permissionOutcomes == [.cancelled(CancelledPermissionOutcome())])
    }

    // MARK: - Elicitations

    @Test func aSessionElicitationForAnOpenSessionLandsInItsModelAndTheAnswerReachesTheAgent() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let session = routed.openTestSession()
        let request = ElicitationFixtures.formRequest(scope: .session(ElicitationFixtures.sessionScope))

        let call = try await routed.startElicitation(request, on: session)
        let pending = try #require(session.pendingElicitations.first)
        #expect(pending.request == request)
        session.acceptElicitation(pending.id, content: formContent)

        // The require stops the test before the await below, which would
        // suspend for ever when the elicitation stays pending.
        try #require(session.pendingElicitations.isEmpty)
        let response = try await call.value
        #expect(response == ElicitationResponseWire.acceptResponse(content: formContent))
        #expect(routed.loggedMessages.isEmpty)
    }

    @Test func aSessionElicitationForAnUnknownSessionAnswersCancelWithOneWarning() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let scope = ElicitationSessionScope(sessionId: unknownSession)

        let response = try await routed.agentConnection.createElicitation(
            ElicitationFixtures.formRequest(scope: .session(scope))
        )

        #expect(response == ElicitationResponseWire.cancelResponse)
        #expect(routed.loggedMessages.count == 1)
    }

    @Test func aRequestScopedElicitationForARequestNotInFlightAnswersCancelWithOneWarning() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let session = routed.openTestSession()

        let response = try await routed.agentConnection.createElicitation(
            ElicitationFixtures.formRequest(scope: .request(ElicitationFixtures.requestScope))
        )

        #expect(response == ElicitationResponseWire.cancelResponse)
        #expect(session.pendingElicitations.isEmpty)
        #expect(routed.model.pendingElicitations.isEmpty)
        #expect(routed.loggedMessages.count == 1)
    }

    @Test func anElicitationOfAnUnknownModeAnswersCancelWithOneWarning() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        _ = routed.openTestSession()
        let request = CreateElicitationRequest(
            message: ElicitationFixtures.formMessage,
            mode: .unknown("telepathy", .object([:]))
        )

        let response = try await routed.agentConnection.createElicitation(request)

        #expect(response == ElicitationResponseWire.cancelResponse)
        #expect(routed.loggedMessages.count == 1)
    }

    // MARK: - Elicitation complete

    @Test func aUrlElicitationCompleteClosesTheMatchingPendingElicitation() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let session = routed.openTestSession()
        let request = ElicitationFixtures.urlRequest(scope: .session(ElicitationFixtures.sessionScope))
        let call = try await routed.startElicitation(request, on: session)

        try await routed.agentConnection.elicitationComplete(
            CompleteElicitationNotification(elicitationId: ElicitationFixtures.urlID)
        )

        let response = try await call.value
        #expect(response == ElicitationResponseWire.acceptResponse(content: nil))
        #expect(session.pendingElicitations.isEmpty)
    }

    @Test func anElicitationCompleteThatNoSessionHoldsLeavesEachPendingElicitation() async throws {
        let routed = await RoutedModel()
        defer { await routed.model.disconnectAtEnd() }
        let session = routed.openTestSession()
        let request = ElicitationFixtures.urlRequest(scope: .session(ElicitationFixtures.sessionScope))
        let call = try await routed.startElicitation(request, on: session)

        #expect(!routed.model.completeElicitation(elicitationId: ElicitationId(rawValue: "elicit-other")))

        #expect(session.pendingElicitations.map(\.request) == [request])
        session.cancelAllPending()
        // The require stops the test before the await below, which would
        // suspend for ever when the elicitation stays pending.
        try #require(session.pendingElicitations.isEmpty)
        #expect(try await call.value == ElicitationResponseWire.cancelResponse)
    }
}
