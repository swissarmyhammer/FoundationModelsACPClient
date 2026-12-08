import Foundation
import FoundationModelsACP
import Synchronization

@testable import FoundationModelsACPClient

/// A stub agent that sends a fixed update script during one prompt turn.
///
/// The connection read loop applies each notification in wire order before
/// it delivers the prompt acknowledgement, so a test can assert on the final
/// observable state after the prompt call returns.
///
/// A stub built with a new-session error refuses each `session/new` with
/// that error, and sends no update. In the same way, a list error refuses
/// each `session/list`, and a delete error refuses each `session/delete`.
/// `ConnectionModelAuthRequiredTests` uses these errors to send a `-32000`
/// answer to each request of ``ConnectionModel``, and the prompt error and
/// the set-config-option error to send it to the requests of a session.
///
/// The stub answers `session/new` with the session the script belongs to,
/// because a test that drives the whole turn path opens a session before it
/// prompts. The answer carries the `newSessionCommands` the test chose, and
/// the stub sends the `newSessionScript` before the answer, so a test can
/// prove that an update which comes before the session id is not lost. The
/// stub sends the `afterNewSessionScript` after the answer: the connection
/// writes the answer first, so a test can prove that an update which follows
/// the answer is in the model. A stub built with a list of new-session ids
/// answers each `session/new` with the next id of that list, so a test can
/// open more than one session. When the list is empty, the answer has the
/// session the script belongs to.
///
/// `session/resume` sends the `resumeSessionScript` as the replay, and then
/// refuses with the error the test chose, or answers with the
/// `resumeSessionCommands` when the test chose no error. The default is the
/// `methodNotFound` refusal of an agent that does not implement the method.
/// A stub built with a resume gate holds the answer, after the replay, until
/// the test opens that gate.
///
/// Every other session method stays unanswered: no test needs one, and a
/// stub that answers a method it does not model would hide a mistake.
///
/// `session/cancel` sends the `cancelScript` the test chose. The default is no
/// script at all, which is the agent that IGNORES a cancellation; a test that
/// cancels a turn gives it an `idle` update carrying
/// the `cancelled` stop reason, which is how the schema confirms a
/// cancellation.
///
/// `session/close` refuses with the error the test chose, or accepts the
/// close when the test chose no error. The default is the `methodNotFound`
/// refusal an agent that does not implement the optional method sends, and a
/// test that needs another answer asks for an error with another code.
///
/// `session/set_config_option` refuses with the error the test chose, or
/// accepts each request with no option when the test chose no error, so a
/// test can prove that the request reached the agent.
///
/// A stub built with an elicitation asks the client for that elicitation
/// before it sends the script. The prompt turn then ends only after the
/// client answered, which is how a test proves that a headless client
/// refuses at once rather than waiting for a person. A stub built with a
/// permission request asks for that permission first, in the same way, and
/// records the outcome of the answer in ``permissionOutcomes``. The stub
/// records each answer to its elicitation in ``elicitationResponses``.
///
/// A stub built with a prompt error refuses each prompt with that error, and
/// sends no update. `ContentSafetyTests` uses it to prove that the message
/// text of a refusal does not go into telemetry.
///
/// The stub records the working directory of each `session/new` it answered,
/// because the wire request is the only place that value is observable. The
/// stub also records the `mcpServers` of each `session/new` and `session/resume`,
/// so `ConnectionModelSessionTests` can assert which servers went on the
/// wire.
///
/// The stub also records the `_meta` of each request and notification that it
/// gets, because the `_meta` is where the W3C trace context of the client
/// crosses the process boundary. `ClientRequestSpanTests` reads
/// ``receivedMeta`` to find the `traceparent` that the agent got.
///
/// The stub answers `initialize` with the capabilities and the auth methods
/// that the test chose. The default is no capability and no auth method.
/// `auth/login` and `auth/logout` each succeed, or refuse with the error that
/// the test chose. `ConnectionModelInitializeTests` uses these three to drive
/// the capability flags and the auth state of ``ConnectionModel``.
///
/// A stub built with a login gate holds each `auth/login` until the test
/// opens that gate, so the login request stays in flight.
/// `ConnectionModelElicitationTests` sends a request-scoped elicitation while
/// the login waits, and then opens the gate to finish the request. A logout
/// gate holds each `auth/logout` in the same way.
/// `ConnectionModelInitializeTests` closes the connection while a login or a
/// logout waits at its gate.
///
/// `session/fork` answers with the session the script belongs to, so the
/// `resumeSessionScript` of a later resume of the fork goes to the fork. A
/// stub built with a fork session id answers with that id instead. The
/// stub records each fork request, so `ConnectionModelForkTests` can assert
/// on its fields. A stub built with a fork gate holds each answer until the
/// test opens that gate.
///
/// A stub built with a new-session gate holds each `session/new` until the
/// test opens that gate, in the same way. `ConnectionModelSessionTests` holds
/// the answer so that it can close the connection between the answer and the
/// moment the model reads it.
///
/// `session/list` answers with the page that the test keyed by the cursor of
/// the request, and refuses a cursor with no page with `invalidParams`. A
/// stub built with a gate for a cursor holds the answer of that page until
/// the test opens the gate. `session/delete` accepts each delete. The stub
/// records each list request and each delete request, so
/// `ConnectionModelListTests` can assert on their order and their
/// parameters.
///
/// The `script` goes out BEFORE the prompt answer, which is the order a test
/// wants when it asserts on landed state after the prompt call returned. That
/// order cannot tell a client that ends its turn on the prompt answer from
/// one that ends it on `idle`, because the answer is last either way. The
/// `deferredScript` is the other order: each of its steps goes out after the
/// answer, when the test opens that step's gate. `ClientRequestMetricsTests`
/// uses it to prove that the prompt answer comes before `idle`.
final class ScriptedStubAgent: Agent {
    /// The connection back to the client.
    private let connection: AgentSideConnection

    /// The session that the script belongs to.
    private let session: SessionId

    /// The working directory of each `session/new` this stub answered, in
    /// arrival order.
    ///
    /// The connection serves `session/new` on a task of its own, so the
    /// record must tolerate a write from a thread other than the test body's.
    private let workingDirectories = ThreadSafeBuffer<AbsolutePath>()

    /// The working directory of the last `session/new` this stub answered, or
    /// `nil` when it answered none.
    var lastWorkingDirectory: AbsolutePath? {
        workingDirectories.elements.last
    }

    /// The `mcpServers` field of each `session/new` this stub got, in
    /// arrival order. A `nil` item is a request with no field.
    ///
    /// The connection serves `session/new` on a task of its own, so the
    /// record must tolerate a write from a thread other than the test body's.
    private let newSessionMCPServerRecord = ThreadSafeBuffer<[MCPServer]?>()

    /// The `mcpServers` field of each `session/new` this stub got, in
    /// arrival order. A `nil` item is a request with no field.
    var newSessionMCPServers: [[MCPServer]?] {
        newSessionMCPServerRecord.elements
    }

    /// The `mcpServers` field of each `session/resume` this stub got, in
    /// arrival order. A `nil` item is a request with no field.
    ///
    /// The connection serves `session/resume` on a task of its own, so the
    /// record must tolerate a write from a thread other than the test body's.
    private let resumeSessionMCPServerRecord = ThreadSafeBuffer<[MCPServer]?>()

    /// The `mcpServers` field of each `session/resume` this stub got, in
    /// arrival order. A `nil` item is a request with no field.
    var resumeSessionMCPServers: [[MCPServer]?] {
        resumeSessionMCPServerRecord.elements
    }

    /// The `_meta` of each request and notification this stub got, in
    /// arrival order.
    ///
    /// The connection serves each message on a task of its own, so the record
    /// must tolerate a write from a thread other than the test body's.
    private let receivedMetaRecord = ThreadSafeBuffer<ReceivedMeta>()

    /// The `_meta` of each request and notification this stub got, in
    /// arrival order.
    var receivedMeta: [ReceivedMeta] {
        receivedMetaRecord.elements
    }

    /// Gives the `_meta` that this stub got for one method.
    ///
    /// - Parameter method: The ACP method.
    /// - Returns: The `_meta` of each message of that method, in arrival
    ///   order.
    func receivedMeta(of method: String) -> [JSONValue?] {
        receivedMeta.filter { $0.method == method }.map(\.meta)
    }

    /// The updates to send, in order, when a prompt arrives.
    private let script: [SessionUpdate]

    /// The elicitation to ask for when a prompt arrives, or `nil` to ask
    /// for none.
    private let elicitation: CreateElicitationRequest?

    /// The permission request to send when a prompt arrives, or `nil` to
    /// send none.
    private let permissionRequest: RequestPermissionRequest?

    /// The outcome of each permission request that the client answered, in
    /// answer order.
    ///
    /// The connection serves `session/prompt` on a task of its own, so the
    /// record must tolerate a write from a thread other than the test body's.
    private let permissionOutcomeRecord = ThreadSafeBuffer<RequestPermissionOutcome>()

    /// The outcome of each permission request that the client answered, in
    /// answer order.
    var permissionOutcomes: [RequestPermissionOutcome] {
        permissionOutcomeRecord.elements
    }

    /// The record that ``elicitationResponses`` reads.
    private let elicitationResponseRecord = ThreadSafeBuffer<CreateElicitationResponse>()

    /// The answer of the client to each elicitation of this stub, in answer
    /// order.
    var elicitationResponses: [CreateElicitationResponse] {
        elicitationResponseRecord.elements
    }

    /// The error to refuse each prompt with, or `nil` to answer each prompt.
    private let promptError: RequestError?

    /// The error this stub answers `session/close` with, or `nil` to accept
    /// each close.
    private let closeSessionError: RequestError?

    /// The error to refuse each `session/new` with, or `nil` to answer each
    /// new session.
    private let newSessionError: RequestError?

    /// The error to refuse each `session/list` with, or `nil` to answer
    /// each list with the page of its cursor.
    private let listSessionsError: RequestError?

    /// The error to refuse each `session/delete` with, or `nil` to accept
    /// each delete.
    private let deleteSessionError: RequestError?

    /// The error to refuse each `session/set_config_option` with, or `nil`
    /// to accept each request.
    private let setConfigOptionError: RequestError?

    /// The updates to send, in order, before the `session/new` answer.
    private let newSessionScript: [SessionUpdate]

    /// The updates to send, in order, after the `session/new` answer.
    private let afterNewSessionScript: [SessionUpdate]

    /// The command list of the `session/new` answer, or `nil` to leave the
    /// member out.
    private let newSessionCommands: [AvailableCommand]?

    /// The session ids that the next `session/new` answers give, in order.
    /// Each answer takes the first id. When the list is empty, the answer
    /// has ``session``.
    ///
    /// The connection serves `session/new` on a task of its own, so the
    /// list must tolerate a change from a thread other than the test body's.
    private let remainingNewSessionIds: Mutex<[SessionId]>

    /// The updates to send, in order, as the replay of a `session/resume`,
    /// before its answer.
    private let resumeSessionScript: [SessionUpdate]

    /// The command list of the `session/resume` answer, or `nil` to leave
    /// the member out.
    private let resumeSessionCommands: [AvailableCommand]?

    /// The error this stub answers `session/resume` with, or `nil` to
    /// accept each resume.
    private let resumeSessionError: RequestError?

    /// The gate that must open before each `session/resume` answers, or
    /// `nil` to answer each resume at once.
    private let resumeSessionGate: UpdateGate?

    /// The updates to send after the prompt answer, one step per gate.
    private let deferredScript: [GatedUpdates]

    /// The updates to send when `session/cancel` arrives, in order.
    ///
    /// An empty script is the agent that IGNORES a cancellation, which is a
    /// conformant thing for an agent to be: `session/cancel` is a
    /// notification, and the schema confirms a cancellation with an `idle`
    /// `state_update` that this agent is free never to send.
    private let cancelScript: [SessionUpdate]

    /// The capabilities this stub answers `initialize` with.
    private let capabilities: AgentCapabilities

    /// The auth methods this stub answers `initialize` with, or `nil` to
    /// leave the member out.
    private let authMethods: [AuthMethod]?

    /// The `_meta` this stub answers `initialize` with, or `nil` to leave the
    /// member out.
    private let initializeMeta: JSONValue?

    /// The error to refuse each `auth/login` with, or `nil` to accept each
    /// login.
    private let loginError: RequestError?

    /// The gate that must open before each `auth/login` answers, or `nil` to
    /// answer each login at once.
    private let loginGate: UpdateGate?

    /// The error to refuse each `auth/logout` with, or `nil` to accept each
    /// logout.
    private let logoutError: RequestError?

    /// The gate that must open before each `auth/logout` answers, or `nil`
    /// to answer each logout at once.
    private let logoutGate: UpdateGate?

    /// The gate that must open before each `session/new` answers, or `nil`
    /// to answer each new session at once.
    private let newSessionGate: UpdateGate?

    /// The page that `session/list` answers, keyed by the cursor of the
    /// request. The `nil` key is the first page.
    private let sessionListPages: [SessionListCursor?: ListSessionsResponse]

    /// The gate that must open before the page of a cursor answers, keyed by
    /// that cursor. A cursor with no gate answers at once.
    private let sessionListGates: [SessionListCursor?: UpdateGate]

    /// Each `session/list` request this stub got, in arrival order.
    ///
    /// The connection serves each request on a task of its own, so the record
    /// must tolerate a write from a thread other than the test body's.
    private let listRequestRecord = ThreadSafeBuffer<ListSessionsRequest>()

    /// Each `session/list` request this stub got, in arrival order.
    var listRequests: [ListSessionsRequest] {
        listRequestRecord.elements
    }

    /// Each `session/delete` request this stub got, in arrival order.
    private let deleteRequestRecord = ThreadSafeBuffer<DeleteSessionRequest>()

    /// Each `session/delete` request this stub got, in arrival order.
    var deleteRequests: [DeleteSessionRequest] {
        deleteRequestRecord.elements
    }

    /// Each `session/fork` request this stub got, in arrival order.
    ///
    /// The connection serves each request on a task of its own, so the record
    /// must tolerate a write from a thread other than the test body's.
    private let forkRequestRecord = ThreadSafeBuffer<ForkSessionRequest>()

    /// Each `session/fork` request this stub got, in arrival order.
    var forkRequests: [ForkSessionRequest] {
        forkRequestRecord.elements
    }

    /// The gate that must open before each `session/fork` answers, or `nil`
    /// to answer each fork at once.
    private let forkSessionGate: UpdateGate?

    /// The session id of each `session/fork` answer.
    private let forkSessionId: SessionId

    /// Creates the stub.
    ///
    /// - Parameters:
    ///   - connection: The connection back to the client.
    ///   - session: The session that the script belongs to.
    ///   - script: The updates to send during the prompt turn, before the
    ///     prompt answer.
    ///   - deferredScript: The updates to send after the prompt answer, one
    ///     step per gate, in order.
    ///   - cancelScript: The updates to send when `session/cancel` arrives.
    ///     The default is none, which is the agent that ignores a
    ///     cancellation.
    ///   - elicitation: The elicitation to ask for at the start of the
    ///     prompt turn, or `nil` to ask for none.
    ///   - permissionRequest: The permission to ask for at the start of the
    ///     prompt turn, before the elicitation, or `nil` to ask for none.
    ///   - promptError: The error to refuse each prompt with, or `nil` to
    ///     answer each prompt.
    ///   - closeSessionError: The error to answer `session/close` with, or
    ///     `nil` to accept each close.
    ///   - newSessionError: The error to refuse each `session/new` with, or
    ///     `nil` to answer each new session.
    ///   - listSessionsError: The error to refuse each `session/list` with,
    ///     or `nil` to answer each list with the page of its cursor.
    ///   - deleteSessionError: The error to refuse each `session/delete`
    ///     with, or `nil` to accept each delete.
    ///   - setConfigOptionError: The error to refuse each
    ///     `session/set_config_option` with, or `nil` to accept each request.
    ///   - newSessionScript: The updates to send before the `session/new`
    ///     answer.
    ///   - afterNewSessionScript: The updates to send after the `session/new`
    ///     answer.
    ///   - newSessionCommands: The command list of the `session/new` answer,
    ///     or `nil` to leave the member out.
    ///   - newSessionIds: The session id of each `session/new` answer, in
    ///     order. When the list is empty, the answer has `session`.
    ///   - resumeSessionScript: The updates to send as the replay of a
    ///     `session/resume`, before its answer.
    ///   - resumeSessionCommands: The command list of the `session/resume`
    ///     answer, or `nil` to leave the member out.
    ///   - resumeSessionError: The error to answer `session/resume` with, or
    ///     `nil` to accept each resume.
    ///   - resumeSessionGate: The gate that must open before each
    ///     `session/resume` answers, or `nil` to answer each resume at once.
    ///   - capabilities: The capabilities to answer `initialize` with.
    ///   - authMethods: The auth methods to answer `initialize` with, or
    ///     `nil` to leave the member out.
    ///   - initializeMeta: The `_meta` to answer `initialize` with, or `nil`
    ///     to leave the member out.
    ///   - loginError: The error to refuse each `auth/login` with, or `nil`
    ///     to accept each login.
    ///   - loginGate: The gate that must open before each `auth/login`
    ///     answers, or `nil` to answer each login at once.
    ///   - logoutError: The error to refuse each `auth/logout` with, or
    ///     `nil` to accept each logout.
    ///   - logoutGate: The gate that must open before each `auth/logout`
    ///     answers, or `nil` to answer each logout at once.
    ///   - newSessionGate: The gate that must open before each `session/new`
    ///     answers, or `nil` to answer each new session at once.
    ///   - sessionListPages: The page that `session/list` answers, keyed by
    ///     the cursor of the request; the `nil` key is the first page.
    ///   - sessionListGates: The gate that must open before the page of a
    ///     cursor answers, keyed by that cursor.
    ///   - forkSessionGate: The gate that must open before each
    ///     `session/fork` answers, or `nil` to answer each fork at once.
    ///   - forkSessionId: The session id of each `session/fork` answer, or
    ///     `nil` to answer with `session`.
    init(
        connection: AgentSideConnection,
        session: SessionId,
        script: [SessionUpdate],
        deferredScript: [GatedUpdates] = [],
        cancelScript: [SessionUpdate] = [],
        elicitation: CreateElicitationRequest? = nil,
        permissionRequest: RequestPermissionRequest? = nil,
        promptError: RequestError? = nil,
        closeSessionError: RequestError? = .methodNotFound(ClientRequestSpan.Method.closeSession),
        newSessionError: RequestError? = nil,
        listSessionsError: RequestError? = nil,
        deleteSessionError: RequestError? = nil,
        setConfigOptionError: RequestError? = nil,
        newSessionScript: [SessionUpdate] = [],
        afterNewSessionScript: [SessionUpdate] = [],
        newSessionCommands: [AvailableCommand]? = nil,
        newSessionIds: [SessionId] = [],
        resumeSessionScript: [SessionUpdate] = [],
        resumeSessionCommands: [AvailableCommand]? = nil,
        resumeSessionError: RequestError? = .methodNotFound(ClientRequestSpan.Method.resumeSession),
        resumeSessionGate: UpdateGate? = nil,
        capabilities: AgentCapabilities = AgentCapabilities(),
        authMethods: [AuthMethod]? = nil,
        initializeMeta: JSONValue? = nil,
        loginError: RequestError? = nil,
        loginGate: UpdateGate? = nil,
        logoutError: RequestError? = nil,
        logoutGate: UpdateGate? = nil,
        newSessionGate: UpdateGate? = nil,
        sessionListPages: [SessionListCursor?: ListSessionsResponse] = [:],
        sessionListGates: [SessionListCursor?: UpdateGate] = [:],
        forkSessionGate: UpdateGate? = nil,
        forkSessionId: SessionId? = nil
    ) {
        self.connection = connection
        self.session = session
        self.script = script
        self.deferredScript = deferredScript
        self.cancelScript = cancelScript
        self.elicitation = elicitation
        self.permissionRequest = permissionRequest
        self.promptError = promptError
        self.closeSessionError = closeSessionError
        self.newSessionError = newSessionError
        self.listSessionsError = listSessionsError
        self.deleteSessionError = deleteSessionError
        self.setConfigOptionError = setConfigOptionError
        self.newSessionScript = newSessionScript
        self.afterNewSessionScript = afterNewSessionScript
        self.newSessionCommands = newSessionCommands
        remainingNewSessionIds = Mutex(newSessionIds)
        self.resumeSessionScript = resumeSessionScript
        self.resumeSessionCommands = resumeSessionCommands
        self.resumeSessionError = resumeSessionError
        self.resumeSessionGate = resumeSessionGate
        self.capabilities = capabilities
        self.authMethods = authMethods
        self.initializeMeta = initializeMeta
        self.loginError = loginError
        self.loginGate = loginGate
        self.logoutError = logoutError
        self.logoutGate = logoutGate
        self.newSessionGate = newSessionGate
        self.sessionListPages = sessionListPages
        self.sessionListGates = sessionListGates
        self.forkSessionGate = forkSessionGate
        self.forkSessionId = forkSessionId ?? session
    }

    /// Serves the three methods of the session Trash. Each one records the
    /// `_meta` of its request, and answers with an empty result.
    var extensionHandlers: ExtensionHandlers {
        var handlers = ExtensionHandlers()
        handlers.registerTrash(
            trash: { request in
                self.record(request.meta, of: ClientRequestSpan.Method.trashSession)
                return SAH.Trash.TrashResponse()
            },
            putBack: { request in
                self.record(request.meta, of: ClientRequestSpan.Method.putBackSession)
                return SAH.Trash.PutBackResponse()
            },
            emptyTrash: { request in
                self.record(request.meta, of: ClientRequestSpan.Method.emptyTrash)
                return SAH.Trash.EmptyTrashResponse()
            }
        )
        return handlers
    }

    func initialize(_ params: InitializeRequest) async throws -> InitializeResponse {
        record(params.meta, of: ClientRequestSpan.Method.initialize)
        return InitializeResponse(
            info: Implementation(name: "stub-agent", version: "1.0.0"),
            protocolVersion: params.protocolVersion,
            authMethods: authMethods,
            capabilities: capabilities,
            meta: initializeMeta
        )
    }

    func loginAuth(_ params: LoginAuthRequest) async throws -> LoginAuthResponse {
        record(params.meta, of: ClientRequestSpan.Method.login)
        await loginGate?.wait()
        if let loginError {
            throw loginError
        }
        return LoginAuthResponse()
    }

    func logoutAuth(_ params: LogoutAuthRequest) async throws -> LogoutAuthResponse {
        record(params.meta, of: ClientRequestSpan.Method.logout)
        await logoutGate?.wait()
        if let logoutError {
            throw logoutError
        }
        return LogoutAuthResponse()
    }

    func newSession(_ params: NewSessionRequest) async throws -> NewSessionResponse {
        record(params.meta, of: ClientRequestSpan.Method.newSession)
        workingDirectories.append(params.cwd)
        newSessionMCPServerRecord.append(params.mcpServers)
        await newSessionGate?.wait()
        if let newSessionError {
            throw newSessionError
        }
        for update in newSessionScript {
            try await send(update)
        }
        sendAfterTheAnswer(afterNewSessionScript)
        return NewSessionResponse(sessionId: takeNewSessionId(), availableCommands: newSessionCommands)
    }

    /// Takes the session id of the next `session/new` answer.
    ///
    /// - Returns: The first id of ``remainingNewSessionIds``, which the call
    ///   removes, or ``session`` when the list is empty.
    private func takeNewSessionId() -> SessionId {
        remainingNewSessionIds.withLock { ids in
            ids.isEmpty ? session : ids.removeFirst()
        }
    }

    func listSessions(_ params: ListSessionsRequest) async throws -> ListSessionsResponse {
        record(params.meta, of: ClientRequestSpan.Method.listSessions)
        listRequestRecord.append(params)
        await sessionListGates[params.cursor]?.wait()
        if let listSessionsError {
            throw listSessionsError
        }
        guard let page = sessionListPages[params.cursor] else {
            throw RequestError.invalidParams
        }
        return page
    }

    func deleteSession(_ params: DeleteSessionRequest) async throws -> DeleteSessionResponse {
        record(params.meta, of: ClientRequestSpan.Method.deleteSession)
        deleteRequestRecord.append(params)
        if let deleteSessionError {
            throw deleteSessionError
        }
        return DeleteSessionResponse()
    }

    func resumeSession(_ params: ResumeSessionRequest) async throws -> ResumeSessionResponse {
        record(params.meta, of: ClientRequestSpan.Method.resumeSession)
        resumeSessionMCPServerRecord.append(params.mcpServers)
        for update in resumeSessionScript {
            try await send(update)
        }
        await resumeSessionGate?.wait()
        if let resumeSessionError {
            throw resumeSessionError
        }
        return ResumeSessionResponse(availableCommands: resumeSessionCommands)
    }

    func forkSession(_ params: ForkSessionRequest) async throws -> ForkSessionResponse {
        record(params.meta, of: ClientRequestSpan.Method.forkSession)
        forkRequestRecord.append(params)
        await forkSessionGate?.wait()
        return ForkSessionResponse(sessionId: forkSessionId)
    }

    func closeSession(_ params: CloseSessionRequest) async throws -> CloseSessionResponse {
        record(params.meta, of: ClientRequestSpan.Method.closeSession)
        if let closeSessionError {
            throw closeSessionError
        }
        return CloseSessionResponse()
    }

    func setSessionConfigOption(_ params: SetSessionConfigOptionRequest) async throws -> SetSessionConfigOptionResponse {
        record(params.meta, of: ClientRequestSpan.Method.setConfigOption)
        if let setConfigOptionError {
            throw setConfigOptionError
        }
        return SetSessionConfigOptionResponse(configOptions: [])
    }

    func prompt(_ params: PromptRequest) async throws -> PromptResponse {
        record(params.meta, of: ClientRequestSpan.Method.prompt)
        if let promptError {
            throw promptError
        }
        if let permissionRequest {
            let response = try await connection.requestPermission(permissionRequest)
            permissionOutcomeRecord.append(response.outcome)
        }
        if let elicitation {
            let response = try await connection.createElicitation(elicitation)
            elicitationResponseRecord.append(response)
        }
        for update in script {
            try await send(update)
        }
        startDeferredScript()
        return testPromptResponse
    }

    func sessionCancel(_ params: CancelSessionNotification) async {
        record(params.meta, of: ClientRequestSpan.Method.cancelSession)
        for update in cancelScript {
            // A notification has no answer that could carry a failure, and a
            // client that tore its connection down right after it cancelled is
            // a shape that a client can take. Neither is a reason to trap.
            try? await send(update)
        }
    }

    /// Records the `_meta` of one request or notification that this stub got.
    ///
    /// - Parameters:
    ///   - meta: The `_meta` of the message, or `nil` when it has none.
    ///   - method: The ACP method of the message.
    private func record(_ meta: JSONValue?, of method: String) {
        receivedMetaRecord.append(ReceivedMeta(method: method, meta: meta))
    }

    /// Sends one update for this stub's session.
    ///
    /// - Parameter update: The update to send.
    /// - Throws: Whatever the connection threw.
    private func send(_ update: SessionUpdate) async throws {
        try await connection.sessionUpdate(
            UpdateSessionNotification(sessionId: session, update: update)
        )
    }

    /// Sends updates after the connection wrote the answer of the request
    /// that this stub handles now.
    ///
    /// `AgentSideConnection.afterRespondingToCurrentRequest(_:)` runs the
    /// sends on the task that wrote the answer, so the updates never reach
    /// the wire before it. An empty script defers no work.
    ///
    /// - Parameter updates: The updates to send, in order.
    private func sendAfterTheAnswer(_ updates: [SessionUpdate]) {
        guard !updates.isEmpty else { return }
        connection.afterRespondingToCurrentRequest { [self] in
            for update in updates {
                // A test that tore the connection down after the answer has
                // nowhere left to send the rest of the script.
                guard (try? await send(update)) != nil else { return }
            }
        }
    }

    /// Starts the task that sends ``deferredScript``, one step per gate.
    ///
    /// The task is unstructured on purpose. The whole point of the deferred
    /// script is that the agent ANSWERS the prompt while the turn is still
    /// running, so the sending has to outlive `prompt(_:)`, and a structured
    /// child of `prompt(_:)` could not. An empty script ends the task at
    /// once.
    private func startDeferredScript() {
        let steps = deferredScript
        Task { [self] in
            for step in steps {
                await step.gate.wait()
                for update in step.updates {
                    do {
                        try await send(update)
                    } catch {
                        // The test tore the connection down before it opened
                        // this gate, so the rest of the script has nowhere
                        // left to go.
                        return
                    }
                }
            }
        }
    }
}

/// The `_meta` of one request or notification that a ``ScriptedStubAgent``
/// got.
struct ReceivedMeta: Sendable {
    /// The ACP method of the message, for example `session/prompt`.
    let method: String

    /// The `_meta` of the message, or `nil` when it has none.
    let meta: JSONValue?
}

/// A one-way gate that a test opens to release a stub agent's next updates.
///
/// A test that wants an update to arrive at a chosen moment cannot race it:
/// it holds the gate closed, asserts what it needs to assert, and then opens
/// the gate. A gate opens one time and stays open.
///
/// Only ``open()`` lets a waiter through. The cancel of a waiting task does
/// not: a stub agent that cancels one request while another request waits at
/// the same gate must not open it for the other request.
final class UpdateGate: Sendable {
    /// The state of the gate.
    private struct State {
        /// Whether ``open()`` ran.
        var isOpen = false

        /// The callers that wait for the gate to open.
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    /// The state of the gate, which any task can reach.
    private let state = Mutex(State())

    /// Builds a closed gate.
    init() {}

    /// Opens the gate, and lets each waiting caller through.
    func open() {
        let released = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.isOpen = true
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        for waiter in released {
            waiter.resume()
        }
    }

    /// Waits until the gate opens. The call returns at once when the gate is
    /// open, and a cancel of the calling task does not end the wait.
    func wait() async {
        await withCheckedContinuation { waiter in
            let isOpen = state.withLock { state -> Bool in
                guard !state.isOpen else { return true }
                state.waiters.append(waiter)
                return false
            }
            if isOpen {
                waiter.resume()
            }
        }
    }
}

/// One step of a ``ScriptedStubAgent`` deferred script: the updates to send,
/// and the gate that releases them.
struct GatedUpdates: Sendable {
    /// The gate that must open before the updates go out.
    let gate: UpdateGate

    /// The updates to send once the gate opens, in order.
    let updates: [SessionUpdate]
}
