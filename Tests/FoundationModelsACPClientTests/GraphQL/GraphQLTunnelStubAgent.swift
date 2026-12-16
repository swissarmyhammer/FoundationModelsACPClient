import FoundationModelsACP
import Synchronization

/// What the ``GraphQLTunnelStubAgent`` does for each `_sah/graphql/subscribe`.
///
/// The agent sends each notification of the script before it answers the
/// subscribe request. The real tunnel can do the same, because it starts the
/// task of the subscription before it answers. Thus a client that routes the
/// subscription id only after the answer loses these notifications.
struct GraphQLSubscriptionScript: Sendable {
    /// The last message of the subscription.
    enum End: Sendable {
        /// The agent sends `_sah/graphql/complete`.
        case complete

        /// The agent sends `_sah/graphql/error` with these GraphQL errors.
        case error([JSONValue])

        /// The agent sends no end. The subscription stays open.
        case hold
    }

    /// The results that the agent sends in `_sah/graphql/next`, in order.
    var events: [SAH.GraphQL.ExecutionResult] = []

    /// The results that the agent sends in `_sah/graphql/next` with another
    /// subscription id, before the events of the subscription.
    var foreignEvents: [SAH.GraphQL.ExecutionResult] = []

    /// The last message of the subscription.
    var end: End = .hold

    /// The error that the subscribe request gets in place of its answer, or
    /// `nil` for the answer.
    var refusal: RequestError?

    /// The gate that must open before the subscription is live and the agent
    /// answers, or `nil` to answer at once.
    var answerGate: UpdateGate?

    /// The result that the subscribe request gets in place of a
    /// `SAH.GraphQL.SubscribeResponse`, or `nil` for the response. The agent
    /// starts the subscription in the two cases.
    var malformedAnswer: JSONValue?
}

/// The result of one `_sah/graphql/subscribe` of the ``GraphQLTunnelStubAgent``.
private enum GraphQLSubscribeAnswer: Encodable {
    /// The result of the protocol.
    case started(SAH.GraphQL.SubscribeResponse)

    /// A result that is no `SAH.GraphQL.SubscribeResponse`.
    case malformed(JSONValue)

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .started(let response):
            try response.encode(to: encoder)
        case .malformed(let value):
            try value.encode(to: encoder)
        }
    }
}

/// An agent that serves `initialize` and the `_sah/graphql/*` methods of the
/// GraphQL tunnel, with fixed answers, and records each call.
///
/// The session methods of `Agent` answer method-not-found: the GraphQL tests
/// send no session request.
final class GraphQLTunnelStubAgent: Agent {
    /// The subscription id of the foreign events of a script. No client
    /// subscription has this id.
    static let foreignSubscriptionId = SAH.GraphQL.SubscriptionId(rawValue: "foreign-subscription")

    /// The connection back to the client.
    private let connection: AgentSideConnection

    /// The answer of each `_sah/graphql/execute`.
    private let executeResult: SAH.GraphQL.ExecutionResult

    /// The change that each `_sah/graphql/execute` writes, or `nil` when an
    /// execute writes nothing. The agent sends it to each live subscription
    /// before it answers the execute.
    private let executeChange: SAH.GraphQL.ExecutionResult?

    /// The answer of each `_sah/graphql/endpoints`.
    private let endpointList: [SAH.GraphQL.Endpoint]

    /// What the agent does for each `_sah/graphql/subscribe`.
    private let subscription: GraphQLSubscriptionScript

    /// The SAH object that the agent sends in `_meta.sah` of its
    /// `initialize` answer, or `nil` for an answer with no `_meta`.
    private let initializeMeta: SAH.InitializeMeta?

    /// The params of each `_sah/graphql/execute`, in arrival order.
    let executeRequests = ThreadSafeBuffer<SAH.GraphQL.ExecuteRequest>()

    /// The params of each `_sah/graphql/subscribe`, in arrival order.
    let subscribeRequests = ThreadSafeBuffer<SAH.GraphQL.SubscribeRequest>()

    /// The subscription id of each `_sah/graphql/subscribe` that the agent
    /// answered with a result, in answer order.
    let answeredSubscribes = ThreadSafeBuffer<SAH.GraphQL.SubscriptionId>()

    /// The subscription id of each `_sah/graphql/unsubscribe`, in arrival
    /// order.
    let unsubscribes = ThreadSafeBuffer<SAH.GraphQL.SubscriptionId>()

    /// The subscriptions that are live now. A write reaches only these, so a
    /// write before the answer of a subscribe request is lost for it.
    private let liveSubscriptions = Mutex<Set<SAH.GraphQL.SubscriptionId>>([])

    /// Makes the agent.
    ///
    /// - Parameters:
    ///   - connection: The connection back to the client.
    ///   - executeResult: The answer of each `_sah/graphql/execute`.
    ///   - executeChange: The change that each `_sah/graphql/execute` writes,
    ///     or `nil` when an execute writes nothing.
    ///   - endpointList: The answer of each `_sah/graphql/endpoints`.
    ///   - subscription: What the agent does for each
    ///     `_sah/graphql/subscribe`.
    ///   - initializeMeta: The SAH object of the `initialize` answer, or
    ///     `nil` for an answer with no `_meta`.
    init(
        connection: AgentSideConnection,
        executeResult: SAH.GraphQL.ExecutionResult = SAH.GraphQL.ExecutionResult(),
        executeChange: SAH.GraphQL.ExecutionResult? = nil,
        endpointList: [SAH.GraphQL.Endpoint] = [],
        subscription: GraphQLSubscriptionScript = GraphQLSubscriptionScript(),
        initializeMeta: SAH.InitializeMeta? = nil
    ) {
        self.connection = connection
        self.executeResult = executeResult
        self.executeChange = executeChange
        self.endpointList = endpointList
        self.subscription = subscription
        self.initializeMeta = initializeMeta
    }

    var extensionHandlers: ExtensionHandlers {
        var handlers = ExtensionHandlers()
        handlers.registerMethod(SAH.GraphQL.Method.execute, params: SAH.GraphQL.ExecuteRequest.self) { request in
            self.executeRequests.append(request)
            if let change = self.executeChange {
                for id in self.liveSubscriptions.withLock({ $0 }) {
                    try await self.sendNext(change, for: id)
                }
            }
            return self.executeResult
        }
        handlers.registerMethod(SAH.GraphQL.Method.endpoints, params: SAH.GraphQL.EndpointsRequest.self) { _ in
            SAH.GraphQL.EndpointsResponse(endpoints: self.endpointList)
        }
        handlers.registerMethod(SAH.GraphQL.Method.subscribe, params: SAH.GraphQL.SubscribeRequest.self) { request in
            try await self.subscribe(request)
        }
        handlers.registerNotification(
            SAH.GraphQL.Method.unsubscribe, params: SAH.GraphQL.UnsubscribeNotification.self
        ) { notification in
            self.liveSubscriptions.withLock { _ = $0.remove(notification.subscriptionId) }
            self.unsubscribes.append(notification.subscriptionId)
        }
        return handlers
    }

    /// Serves one `_sah/graphql/subscribe`: records it, sends the
    /// notifications of the script, waits for the gate of the script, makes
    /// the subscription live, and answers.
    ///
    /// - Parameter request: The params of the call.
    /// - Returns: The answer that tells that the subscription started, or the
    ///   malformed answer of the script.
    /// - Throws: The refusal of the script, or an error of the wire.
    private func subscribe(_ request: SAH.GraphQL.SubscribeRequest) async throws -> GraphQLSubscribeAnswer {
        subscribeRequests.append(request)
        if let refusal = subscription.refusal {
            throw refusal
        }
        for event in subscription.foreignEvents {
            try await sendNext(event, for: Self.foreignSubscriptionId)
        }
        for event in subscription.events {
            try await sendNext(event, for: request.subscriptionId)
        }
        try await sendEnd(of: request.subscriptionId)
        await subscription.answerGate?.wait()
        liveSubscriptions.withLock { _ = $0.insert(request.subscriptionId) }
        answeredSubscribes.append(request.subscriptionId)
        return subscription.malformedAnswer.map(GraphQLSubscribeAnswer.malformed) ?? .started(SAH.GraphQL.SubscribeResponse())
    }

    /// Sends one `_sah/graphql/next`.
    ///
    /// - Parameters:
    ///   - event: The result.
    ///   - id: The subscription id of the notification.
    /// - Throws: An error of the wire.
    private func sendNext(_ event: SAH.GraphQL.ExecutionResult, for id: SAH.GraphQL.SubscriptionId) async throws {
        try await connection.sendExtensionNotification(
            SAH.GraphQL.Method.next, SAH.GraphQL.NextNotification(subscriptionId: id, payload: event))
    }

    /// Sends the end of the script, when it has one.
    ///
    /// - Parameter id: The subscription id.
    /// - Throws: An error of the wire.
    private func sendEnd(of id: SAH.GraphQL.SubscriptionId) async throws {
        switch subscription.end {
        case .complete:
            try await connection.sendExtensionNotification(
                SAH.GraphQL.Method.complete, SAH.GraphQL.CompleteNotification(subscriptionId: id))
        case .error(let errors):
            try await connection.sendExtensionNotification(
                SAH.GraphQL.Method.error, SAH.GraphQL.ErrorNotification(subscriptionId: id, payload: errors))
        case .hold:
            break
        }
    }

    func initialize(_ params: InitializeRequest) async throws -> InitializeResponse {
        InitializeResponse(
            info: Implementation(name: "graphql-tunnel-stub-agent", version: "1.0.0"),
            protocolVersion: params.protocolVersion,
            meta: try initializeMeta?.inject(into: nil)
        )
    }

    func newSession(_ params: NewSessionRequest) async throws -> NewSessionResponse {
        throw RequestError.methodNotFound("session/new")
    }

    func listSessions(_ params: ListSessionsRequest) async throws -> ListSessionsResponse {
        throw RequestError.methodNotFound("session/list")
    }

    func resumeSession(_ params: ResumeSessionRequest) async throws -> ResumeSessionResponse {
        throw RequestError.methodNotFound("session/resume")
    }

    func closeSession(_ params: CloseSessionRequest) async throws -> CloseSessionResponse {
        throw RequestError.methodNotFound("session/close")
    }

    func prompt(_ params: PromptRequest) async throws -> PromptResponse {
        throw RequestError.methodNotFound("session/prompt")
    }

    func sessionCancel(_ params: CancelSessionNotification) async {}
}
