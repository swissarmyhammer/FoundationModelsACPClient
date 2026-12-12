import FoundationModelsACP
import Synchronization

/// The `sessions` group of the GraphQL endpoint `sah` of a
/// ``TrashStubAgent``, behind the `_sah/graphql/*` tunnel.
///
/// The stub serves what the client reads of the endpoint of a real agent:
///
/// - `_sah/graphql/endpoints` lists `sah` with the group, with or without a
///   live session, as a real agent does: its schema is composed at its start.
/// - `_sah/graphql/execute` answers the cursor query with ``cursor``, with or
///   without a live session, as a real agent does: it holds the endpoint of
///   the group itself. With a `cursorErrorCode`, it answers with that error
///   and no data.
/// - `_sah/graphql/subscribe` records the subscription and sends nothing. The
///   test sends each change with ``sendChange(of:)``, ends the subscription
///   with ``endSubscription()``, and refuses it with
///   ``refuseSubscription(code:)``.
final class SessionsEndpointStub: Sendable {
    /// The name of the group on the wire.
    static let groupName = "sessions"

    /// The cursor that the group answers the cursor query with.
    static let cursor = "stub-cursor"

    /// The version of the schema that the group reports.
    private static let version = "6"

    /// The connection back to the client, or `nil` before ``attach(_:)``,
    /// behind a lock.
    private let connection = Mutex<AgentSideConnection?>(nil)

    /// Tells whether the endpoint list has the group.
    private let listsGroup: Bool

    /// The gate that holds each answer of the cursor query.
    private let cursorGate: UpdateGate?

    /// The `extensions.code` of the error that answers each cursor query, or
    /// `nil` to answer with ``cursor``.
    private let cursorErrorCode: String?

    /// The params of each `_sah/graphql/execute`, in arrival order.
    let executeRequests = ThreadSafeBuffer<SAH.GraphQL.ExecuteRequest>()

    /// The params of each `_sah/graphql/subscribe`, in arrival order.
    let subscribeRequests = ThreadSafeBuffer<SAH.GraphQL.SubscribeRequest>()

    /// Makes the group.
    ///
    /// - Parameters:
    ///   - listsGroup: Tells whether the endpoint list has the group.
    ///   - cursorGate: The gate that must open before the answer of the cursor
    ///     query goes out, or `nil` to answer at once. The agent makes the
    ///     answer when the request arrives.
    ///   - cursorErrorCode: The `extensions.code` of the error that answers
    ///     each cursor query, or `nil` to answer with ``cursor``.
    init(listsGroup: Bool = true, cursorGate: UpdateGate? = nil, cursorErrorCode: String? = nil) {
        self.listsGroup = listsGroup
        self.cursorGate = cursorGate
        self.cursorErrorCode = cursorErrorCode
    }

    /// Gives the endpoint the connection that sends its notifications.
    ///
    /// - Parameter connection: The connection of the agent.
    func attach(_ connection: AgentSideConnection) {
        self.connection.withLock { $0 = connection }
    }

    /// Registers the methods of the tunnel.
    ///
    /// - Parameter handlers: The extension handlers of the agent.
    func register(into handlers: inout ExtensionHandlers) {
        handlers.registerMethod(SAH.GraphQL.Method.endpoints, params: SAH.GraphQL.EndpointsRequest.self) { _ in
            SAH.GraphQL.EndpointsResponse(endpoints: self.endpointList())
        }
        handlers.registerMethod(SAH.GraphQL.Method.execute, params: SAH.GraphQL.ExecuteRequest.self) { request in
            self.executeRequests.append(request)
            await self.cursorGate?.wait()
            return self.cursorResult()
        }
        handlers.registerMethod(SAH.GraphQL.Method.subscribe, params: SAH.GraphQL.SubscribeRequest.self) { request in
            self.subscribeRequests.append(request)
            return SAH.GraphQL.SubscribeResponse()
        }
        handlers.registerNotification(
            SAH.GraphQL.Method.unsubscribe, params: SAH.GraphQL.UnsubscribeNotification.self
        ) { _ in }
    }

    /// Sends one change of one session to the last subscription.
    ///
    /// - Parameter sessionId: The session that changed.
    /// - Throws: An error of the wire.
    func sendChange(of sessionId: SessionId) async throws {
        let change = JSONValue.object(["changed": .array([.string(sessionId.rawValue)])])
        let (connection, id) = try openSubscription()
        try await connection.sendExtensionNotification(
            SAH.GraphQL.Method.next,
            SAH.GraphQL.NextNotification(
                subscriptionId: id,
                payload: SAH.GraphQL.ExecutionResult(data: .object(["sessionsChanged": change]))))
    }

    /// Refuses the last subscription as a real agent does: one
    /// `_sah/graphql/next` with an error and no data, then
    /// `_sah/graphql/complete`.
    ///
    /// - Parameter code: The `extensions.code` of the error.
    /// - Throws: An error of the wire.
    func refuseSubscription(code: String) async throws {
        let (connection, id) = try openSubscription()
        try await connection.sendExtensionNotification(
            SAH.GraphQL.Method.next,
            SAH.GraphQL.NextNotification(
                subscriptionId: id, payload: SAH.GraphQL.ExecutionResult(errors: [Self.error(code: code)])))
        try await connection.sendExtensionNotification(
            SAH.GraphQL.Method.complete, SAH.GraphQL.CompleteNotification(subscriptionId: id))
    }

    /// Ends the last subscription with `_sah/graphql/error`.
    ///
    /// - Throws: An error of the wire.
    func endSubscription() async throws {
        let (connection, id) = try openSubscription()
        let error = JSONValue.object(["message": .string("RESYNC_REQUIRED")])
        try await connection.sendExtensionNotification(
            SAH.GraphQL.Method.error, SAH.GraphQL.ErrorNotification(subscriptionId: id, payload: [error]))
    }

    /// The endpoints that the tunnel lists.
    ///
    /// - Returns: The endpoint `sah`, with the group when the stub lists it.
    private func endpointList() -> [SAH.GraphQL.Endpoint] {
        let group = SAH.GraphQL.Group(
            name: Self.groupName, scope: SAH.GraphQL.Scope(rawValue: "server"),
            owner: "FoundationModelsMultitool", version: Self.version)
        return [
            SAH.GraphQL.Endpoint(
                name: SAH.GraphQL.oneEndpointName, version: "\(Self.groupName):\(Self.version)", schema: "",
                groups: listsGroup ? [group] : [])
        ]
    }

    /// The answer of the cursor query.
    ///
    /// - Returns: The result with ``cursor``, or the error of
    ///   ``cursorErrorCode`` with no data.
    private func cursorResult() -> SAH.GraphQL.ExecutionResult {
        if let cursorErrorCode {
            return SAH.GraphQL.ExecutionResult(errors: [Self.error(code: cursorErrorCode)])
        }
        let group = JSONValue.object(["cursor": .string(Self.cursor)])
        return SAH.GraphQL.ExecutionResult(data: .object([Self.groupName: group]))
    }

    /// Makes one GraphQL error with a code.
    ///
    /// - Parameter code: The `extensions.code` of the error.
    /// - Returns: The error.
    private static func error(code: String) -> JSONValue {
        .object(["message": .string(code), "extensions": .object(["code": .string(code)])])
    }

    /// Gives the connection and the id of the last subscription.
    ///
    /// - Returns: The connection and the subscription id.
    /// - Throws: `ConnectionError.closed` when no client subscribed.
    private func openSubscription() throws -> (AgentSideConnection, SAH.GraphQL.SubscriptionId) {
        guard let connection = connection.withLock({ $0 }),
            let request = subscribeRequests.elements.last
        else {
            throw ConnectionError.closed
        }
        return (connection, request.subscriptionId)
    }
}
