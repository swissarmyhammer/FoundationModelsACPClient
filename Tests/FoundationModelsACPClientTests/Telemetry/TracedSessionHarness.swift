import Foundation
import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The session harness of the telemetry tests. `ClientRequestSpanTests`,
// `ClientRequestMetricsTests`, `ContentSafetyTests` and
// `AgentRequestSpanRoutingTests` drive the real `ConnectionModel` and
// `SessionModel` with it, in process, over `InMemoryTransport.pair()`, with a
// `ScriptedStubAgent` on the far end. The turn sends its prompt through the
// `SessionModel` of the session, so each span of the prompt opens inside the
// model.

/// The text of the prompt of each turn of the harness.
///
/// Rule 4 of the OpenTelemetry design: no span, log record or metric holds a
/// prompt. The capture of each turn forbids this text.
let tracedPromptText = "Tell me the secret word of the traced turn."

/// A `Client` in front of the router of a connection model that refuses each
/// permission request with the `cancelled` outcome.
///
/// The harness has no user who could select an option, so it gives the agent
/// the answer that a client with no user gives.
private struct PermissionDecliningClient: Client {
    /// The router that this client stands in front of.
    let router: any Client

    func sessionUpdate(_ notification: UpdateSessionNotification) async {
        await router.sessionUpdate(notification)
    }

    func requestPermission(_ params: RequestPermissionRequest) async throws -> RequestPermissionResponse {
        PendingPermissionRequest.cancelledResponse
    }

    func createElicitation(_ params: CreateElicitationRequest) async throws -> CreateElicitationResponse {
        try await router.createElicitation(params)
    }

    func elicitationComplete(_ notification: CompleteElicitationNotification) async {
        await router.elicitationComplete(notification)
    }
}

/// The client that answers each permission request of the agent in a
/// ``TracedSessionHarness``.
enum PermissionRoute {
    /// A client in front of the router refuses each permission request with
    /// the `cancelled` outcome. The test needs no user.
    case decline

    /// The router of the model gives each permission request to the open
    /// session model, and the test answers it through that model.
    case model
}

/// A turn that a ``TracedSessionHarness`` started: the session of the turn,
/// and the task that sends its prompt.
@MainActor
struct RunningTurn {
    /// The model of the session of the turn.
    let session: SessionModel

    /// The task that sends the prompt and waits for the answer of the agent.
    let prompt: Task<Void, any Error>

    /// Tells when the task of the prompt ended, as observable state.
    let promptEnd: TaskEnd

    /// Makes the turn, and starts to watch the end of its prompt.
    ///
    /// - Parameters:
    ///   - session: The model of the session of the turn.
    ///   - prompt: The task that sends the prompt.
    init(session: SessionModel, prompt: Task<Void, any Error>) {
        self.session = session
        self.prompt = prompt
        promptEnd = TaskEnd(of: prompt)
    }

    /// Whether the turn can make no more requests: the prompt ended, or the
    /// session closed. A wait for a request of the agent in this turn uses
    /// it as its failure event. It reads only observable state.
    var hasEnded: Bool {
        promptEnd.hasEnded || session.isClosed
    }

    /// Waits until the agent answers the prompt and reports `idle`. The close
    /// of the session is the failure event of the wait for `idle`.
    ///
    /// - Throws: Whatever the prompt threw, or ``WaitEndedOnFailure`` when the
    ///   session closed before it reported `idle`.
    func finish() async throws {
        try await prompt.value
        try await waitForIdle(of: session)
    }
}

/// A ``ConnectionModel`` over one end of an in-memory pair, with a
/// ``ScriptedStubAgent`` on the other end.
@MainActor
struct TracedSessionHarness {
    /// The connection model under test.
    let model: ConnectionModel

    /// The agent-side connection. A test holds it so the far end of the pair
    /// outlives the test body.
    let agentConnection: AgentSideConnection

    /// The text of the prompt of the turn.
    private let prompt: String

    /// The working directory that `session/new` sends.
    private let cwd: String

    /// The stubs the agent-side factory built. The factory runs one time, so
    /// the list holds one element.
    private let builtAgents: ThreadSafeBuffer<ScriptedStubAgent>

    /// Connects a new model to a new stub over a new pair.
    ///
    /// - Parameters:
    ///   - prompt: The text of the prompt of the turn.
    ///   - cwd: The working directory of the session, or `nil` for the
    ///     working directory of the test process.
    ///   - script: The updates the stub sends before it answers the prompt.
    ///   - deferredScript: The updates the stub sends after it answers the
    ///     prompt, one step per gate.
    ///   - permissionRequest: The permission the stub asks for when the
    ///     prompt arrives, or `nil` to ask for none.
    ///   - permissionRoute: The client that answers the permission request.
    ///     The default refuses it, so the test needs no user.
    ///   - elicitation: The elicitation the stub asks for when the prompt
    ///     arrives, after the permission request, or `nil` to ask for none.
    ///   - promptError: The error the stub refuses the prompt with, or `nil`
    ///     to answer the prompt.
    ///   - closeSessionError: The error the stub answers `session/close` with.
    ///   - logger: The diagnostic sink of the connection model.
    init(
        prompt: String = tracedPromptText,
        cwd: String? = nil,
        script: [SessionUpdate] = [idleState(stopReason: .endTurn)],
        deferredScript: [GatedUpdates] = [],
        permissionRequest: RequestPermissionRequest? = nil,
        permissionRoute: PermissionRoute = .decline,
        elicitation: CreateElicitationRequest? = nil,
        promptError: RequestError? = nil,
        closeSessionError: RequestError = .methodNotFound(ClientRequestSpan.Method.closeSession),
        logger: ACPLogger = .disabled
    ) async {
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let builtAgents = ThreadSafeBuffer<ScriptedStubAgent>()
        self.builtAgents = builtAgents
        self.prompt = prompt
        self.cwd = cwd ?? FileManager.default.currentDirectoryPath
        agentConnection = await AgentSideConnection(
            stream: agentEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { connection in
            let stub = ScriptedStubAgent(
                connection: connection,
                session: testSession,
                script: script,
                deferredScript: deferredScript,
                elicitation: elicitation,
                permissionRequest: permissionRequest,
                promptError: promptError,
                closeSessionError: closeSessionError,
                // The session baseline holds `session/close`, so the
                // connection model sends the close of each session.
                capabilities: AgentCapabilities(session: SessionCapabilities())
            )
            builtAgents.append(stub)
            return stub
        }
        // A zero cadence, so each chunk is in the model when it arrives.
        model = ConnectionModel(coalescingCadence: .zero, clock: ContinuousClock(), logger: logger)
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit) { router in
            switch permissionRoute {
            case .decline: PermissionDecliningClient(router: router)
            case .model: router
            }
        }
    }

    /// Sends `initialize`.
    ///
    /// - Returns: The answer of the agent.
    /// - Throws: Whatever `initialize` threw.
    @discardableResult
    func initialize() async throws -> InitializeResponse {
        try await model.initialize(makeInitializeRequest())
    }

    /// Opens one session.
    ///
    /// - Returns: The model of the session.
    /// - Throws: Whatever `session/new` threw.
    func openSession() async throws -> SessionModel {
        try await model.newSession(NewSessionRequest(cwd: AbsolutePath(rawValue: cwd)))
    }

    /// Starts one turn: opens a session, and starts the task that sends the
    /// prompt. The test can answer the requests of the agent while the turn
    /// runs.
    ///
    /// - Returns: The running turn.
    /// - Throws: Whatever `session/new` threw.
    func startTurn() async throws -> RunningTurn {
        let session = try await openSession()
        let prompt = Task { [prompt] in
            _ = try await session.prompt([textBlock(prompt)])
        }
        return RunningTurn(session: session, prompt: prompt)
    }

    /// Runs one turn: opens a session, sends the prompt, and waits until the
    /// agent reports `idle`.
    ///
    /// - Throws: Whatever `session/new` or the prompt threw.
    func runTurn() async throws {
        try await startTurn().finish()
    }

    /// Sends each request of one whole session: `initialize`, the turn, and
    /// `session/close`.
    ///
    /// - Throws: Whatever `initialize` or the turn threw.
    func runWholeSession() async throws {
        try await initialize()
        try await runTurn()
        try await closeTheTurnSession()
    }

    /// Sends `session/close` for the session the turn opened. The answer of
    /// the agent does not matter here: each test reads the telemetry of the
    /// close, and not its result.
    ///
    /// - Throws: A requirement failure when the turn opened no session.
    func closeTheTurnSession() async throws {
        let session = try #require(model.session(for: testSession))
        try? await model.close(session)
    }

    /// Sends `initialize`, opens one session, and sends `session/close` for
    /// it, with no turn between.
    ///
    /// - Throws: Whatever `initialize` or `session/new` threw.
    func openAndCloseOneSession() async throws {
        try await initialize()
        _ = try await openSession()
        try await closeTheTurnSession()
    }

    /// Gives the `_meta` that the agent got for one method.
    ///
    /// - Parameter method: The ACP method.
    /// - Returns: The `_meta` of each message of that method, in arrival
    ///   order.
    func receivedMeta(of method: String) -> [JSONValue?] {
        builtAgents.elements.last?.receivedMeta(of: method) ?? []
    }

    /// The answer of the client to each elicitation of the agent, in answer
    /// order.
    var elicitationResponses: [CreateElicitationResponse] {
        builtAgents.elements.last?.elicitationResponses ?? []
    }

    /// Closes the connection.
    ///
    /// The first close of a connection sets its close reason, and a second
    /// close changes nothing. So a test can close in a `defer`, also when the
    /// body throws, and also close in its body before it reads the telemetry.
    func teardown() async {
        await model.connection?.close()
        withExtendedLifetime(agentConnection) {}
    }
}
