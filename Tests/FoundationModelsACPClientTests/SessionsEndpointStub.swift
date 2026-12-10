import FoundationModelsACP
import Synchronization

/// The `sessions` GraphQL endpoint of a ``TrashStubAgent``, behind the
/// `_sah/graphql/*` tunnel.
///
/// The stub serves what the client reads of the endpoint of a real agent:
///
/// - `_sah/graphql/endpoints` lists the endpoint only after the agent has a
///   live session, as a real agent does: the endpoint is an endpoint of the
///   `sessions` tool of a session.
/// - `_sah/graphql/execute` answers the cursor query with ``cursor``.
/// - `_sah/graphql/subscribe` records the subscription and sends nothing. The
///   test sends each change with ``sendChange(of:)``, and ends the
///   subscription with ``endSubscription()``.
final class SessionsEndpointStub: Sendable {
    /// The name of the endpoint on the wire.
    static let name = "sessions"

    /// The cursor that the endpoint answers the cursor query with.
    static let cursor = "stub-cursor"

    /// The version of the schema that the endpoint reports.
    private static let version = "6"

    /// The connection of the agent, and whether the agent has a live session.
    private struct State {
        /// The connection back to the client, or `nil` before ``attach(_:)``.
        var connection: AgentSideConnection?

        /// Tells whether the agent has a live session.
        var hasLiveSession: Bool
    }

    /// The state, behind a lock.
    private let state: Mutex<State>

    /// The gate that holds each answer of `_sah/graphql/endpoints`.
    private let endpointsGate: UpdateGate?

    /// Each `_sah/graphql/endpoints` that arrived.
    let endpointsRequests = ThreadSafeBuffer<SAH.GraphQL.EndpointsRequest>()

    /// The params of each `_sah/graphql/subscribe`, in arrival order.
    let subscribeRequests = ThreadSafeBuffer<SAH.GraphQL.SubscribeRequest>()

    /// Makes the endpoint.
    ///
    /// - Parameters:
    ///   - hasLiveSession: Tells whether the agent has a live session from the
    ///     start, for example a session of another client.
    ///   - endpointsGate: The gate that must open before the endpoint list
    ///     goes out, or `nil` to answer at once. The agent makes the list
    ///     when the request arrives.
    init(hasLiveSession: Bool = true, endpointsGate: UpdateGate? = nil) {
        self.endpointsGate = endpointsGate
        state = Mutex(State(hasLiveSession: hasLiveSession))
    }

    /// Gives the endpoint the connection that sends its notifications.
    ///
    /// - Parameter connection: The connection of the agent.
    func attach(_ connection: AgentSideConnection) {
        state.withLock { $0.connection = connection }
    }

    /// Records that the agent has a live session now.
    func sessionDidOpen() {
        state.withLock { $0.hasLiveSession = true }
    }

    /// Registers the methods of the tunnel.
    ///
    /// - Parameter handlers: The extension handlers of the agent.
    func register(into handlers: inout ExtensionHandlers) {
        handlers.registerMethod(SAH.GraphQL.Method.endpoints, params: SAH.GraphQL.EndpointsRequest.self) { request in
            let endpoints = self.endpointList()
            self.endpointsRequests.append(request)
            await self.endpointsGate?.wait()
            return SAH.GraphQL.EndpointsResponse(endpoints: endpoints)
        }
        handlers.registerMethod(SAH.GraphQL.Method.execute, params: SAH.GraphQL.ExecuteRequest.self) { _ in
            SAH.GraphQL.ExecutionResult(data: .object(["cursor": .string(Self.cursor)]))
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
                subscriptionId: id, payload: SAH.GraphQL.ExecutionResult(data: .object(["changes": change]))))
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

    /// The endpoints that the tunnel lists now.
    ///
    /// - Returns: The `sessions` endpoint, or nothing when the agent has no
    ///   live session.
    private func endpointList() -> [SAH.GraphQL.Endpoint] {
        guard state.withLock(\.hasLiveSession) else { return [] }
        return [
            SAH.GraphQL.Endpoint(
                name: Self.name, version: Self.version, scope: SAH.GraphQL.Scope(rawValue: "server"), schema: "")
        ]
    }

    /// Gives the connection and the id of the last subscription.
    ///
    /// - Returns: The connection and the subscription id.
    /// - Throws: `ConnectionError.closed` when no client subscribed.
    private func openSubscription() throws -> (AgentSideConnection, SAH.GraphQL.SubscriptionId) {
        guard let connection = state.withLock(\.connection),
            let request = subscribeRequests.elements.last
        else {
            throw ConnectionError.closed
        }
        return (connection, request.subscriptionId)
    }
}
