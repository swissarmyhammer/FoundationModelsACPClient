import Foundation
import FoundationModelsACP
import Testing

import FoundationModelsACPClient

// The tests of `SAHGraphQLClient` over a real ACP connection. Each test
// connects a `ConnectionModel` to a `GraphQLTunnelStubAgent` in this process,
// over `InMemoryTransport.pair()`, and uses only the public API of the
// client. No wait reads a clock or polls.

/// The session of each request.
private let sessionId = SessionId(rawValue: "session-1")

/// The document of each query.
private let boardQuery = "query Board($id: ID!) { board(id: $id) { name } }"

/// The document of each write.
private let addTaskMutation = "mutation { addTask(input: { title: \"Write the tests\" }) { id } }"

/// The document of each subscription.
private let changesSubscription = "subscription Changes($after: String) { changes(after: $after) { cursor } }"

/// The variables of each subscription.
private let changesVariables: [String: JSONValue] = ["after": .string("cursor-7")]

/// The first result of a subscription.
private let firstEvent = SAH.GraphQL.ExecutionResult(data: .object(["changes": .object(["cursor": .string("c-1")])]))

/// The second result of a subscription.
private let secondEvent = SAH.GraphQL.ExecutionResult(data: .object(["changes": .object(["cursor": .string("c-2")])]))

/// The GraphQL errors of an `_sah/graphql/error`.
private let cursorExpiredErrors: [JSONValue] = [
    .object([
        "message": .string("The cursor expired."),
        "extensions": .object(["code": .string("CURSOR_EXPIRED")]),
    ])
]

/// A connection model to a stub agent, with the agent.
@MainActor
private struct TunnelConnection {
    /// The model of the client side.
    let model: ConnectionModel

    /// The agent of the other side.
    let agent: GraphQLTunnelStubAgent

    /// The agent side of the connection.
    let agentConnection: AgentSideConnection

    /// The client under test, over ``model``.
    var client: SAHGraphQLClient {
        SAHGraphQLClient(connection: model)
    }

    /// Connects a model to a new stub agent.
    ///
    /// - Parameter makeAgent: Makes the agent from the agent side of the
    ///   connection.
    /// - Returns: The connection. Disconnect its model in a `defer` right
    ///   after the call, so the close runs also when the test body throws.
    /// - Throws: An issue when the factory did not run. Before it throws, the
    ///   call disconnects the model.
    static func make(
        _ makeAgent: @escaping @Sendable (AgentSideConnection) -> GraphQLTunnelStubAgent
    ) async throws -> TunnelConnection {
        let made = ThreadSafeBuffer<GraphQLTunnelStubAgent>()
        let connections = ThreadSafeBuffer<AgentSideConnection>()
        let model = await InProcessAgent.makeConnection(requestTimeLimit: inProcessRequestTimeLimit) { connection in
            let agent = makeAgent(connection)
            made.append(agent)
            connections.append(connection)
            return agent
        }
        do {
            return TunnelConnection(
                model: model,
                agent: try #require(made.elements.last),
                agentConnection: try #require(connections.elements.last))
        } catch {
            await model.disconnectAtEnd()
            throw error
        }
    }

    /// Waits until the agent got a `_sah/graphql/subscribe`. The close of the
    /// connection is the failure event.
    ///
    /// - Throws: ``WaitEndedOnFailure`` when the connection closed first.
    func waitForTheSubscribeRequest() async throws {
        try await waitUntil { !agent.subscribeRequests.elements.isEmpty } orFailWhen: { model.state != .connected }
    }

    /// Waits until the agent got a `_sah/graphql/unsubscribe`, and expects
    /// that it is the one of the first subscription. The close of the
    /// connection is the failure event.
    ///
    /// - Throws: ``WaitEndedOnFailure`` when the connection closed first.
    func expectUnsubscribeOfTheSubscription() async throws {
        try await waitUntil { !agent.unsubscribes.elements.isEmpty } orFailWhen: { model.state != .connected }
        let subscribed = try #require(agent.subscribeRequests.elements.first)
        #expect(agent.unsubscribes.elements == [subscribed.subscriptionId])
    }
}

/// Starts the board subscription of the tests on `client`.
///
/// - Parameter client: The client.
/// - Returns: The stream of the subscription, which is live.
/// - Throws: The error of a subscription that did not start.
private func subscribeToChanges(
    on client: SAHGraphQLClient
) async throws -> AsyncThrowingStream<JSONValue, any Error> {
    try await client.subscribe(
        sessionId: sessionId,
        document: changesSubscription,
        variables: changesVariables,
        operationName: "Changes"
    )
}

/// The `method` member of one JSON-RPC frame.
private struct FrameMethod: Decodable {
    /// The method of a request or a notification, or `nil` for a response.
    let method: String?
}

/// A connection model to a stub agent that records each frame that the
/// client writes, in wire order.
///
/// The frames prove which `_sah/graphql/endpoints` requests went out, in the
/// order of the wire.
@MainActor
private struct RecordedTunnelConnection {
    /// The model of the client side.
    let model: ConnectionModel

    /// The agent side of the connection. The test holds it so the agent end
    /// of the pair outlives the test body.
    let agentConnection: AgentSideConnection

    /// Each line that the client wrote to the agent end.
    private let lines: ThreadSafeBuffer<String>

    /// The client under test, over ``model``.
    var client: SAHGraphQLClient {
        SAHGraphQLClient(connection: model)
    }

    /// The method of each request and notification that the client wrote, in
    /// wire order.
    var sentMethods: [String] {
        lines.elements.compactMap { try? JSONDecoder().decode(FrameMethod.self, from: Data($0.utf8)).method }
    }

    /// Makes a connection from its parts. The initializer only assigns the
    /// stored properties; ``make(initializeMeta:)`` connects and sends
    /// `initialize`.
    ///
    /// - Parameters:
    ///   - model: The model of the client side.
    ///   - agentConnection: The agent side of the connection.
    ///   - lines: Gets each line that the client writes to the agent end.
    private init(model: ConnectionModel, agentConnection: AgentSideConnection, lines: ThreadSafeBuffer<String>) {
        self.model = model
        self.agentConnection = agentConnection
        self.lines = lines
    }

    /// Connects a new model to a new stub agent, and sends `initialize`.
    ///
    /// - Parameter initializeMeta: The SAH object of the `initialize` answer
    ///   of the agent, or `nil` for an answer with no `_meta`.
    /// - Returns: The connection. Disconnect its model in a `defer` right
    ///   after the call, so the close runs also when the test body throws.
    /// - Throws: The error of the `initialize`. Before it throws, the call
    ///   disconnects the model.
    static func make(initializeMeta: SAH.InitializeMeta?) async throws -> RecordedTunnelConnection {
        let lines = ThreadSafeBuffer<String>()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let recordedAgentEnd = FrameRecordingTransport(wrapping: agentEnd) { lines.append($0) }
        let agentConnection = await AgentSideConnection(
            stream: recordedAgentEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { connection in
            GraphQLTunnelStubAgent(
                connection: connection, endpointList: [requestEndpoint], initializeMeta: initializeMeta)
        }
        let model = ConnectionModel()
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        do {
            _ = try await model.initialize(makeInitializeRequest())
        } catch {
            await model.disconnectAtEnd()
            throw error
        }
        return RecordedTunnelConnection(model: model, agentConnection: agentConnection, lines: lines)
    }
}

/// The endpoint `sah` of the `initialize` answer in the tests of the SAH
/// object: one group, and so another version than the endpoint of the
/// `_sah/graphql/endpoints` answer, so a test can tell the two lists apart.
private let initializeEndpoint = SAH.GraphQL.Endpoint(
    name: SAH.GraphQL.oneEndpointName, version: "kanban:1", schema: "type Query { kanban: Int }",
    groups: [SAHEndpointFixtures.kanbanGroup])

/// The only endpoint of the `_sah/graphql/endpoints` answer in the tests of
/// the SAH object: the live list of the agent.
private let requestEndpoint = SAHEndpointFixtures.wireEndpoint

@MainActor
@Suite("SAHGraphQLClient over an ACP connection")
struct SAHGraphQLClientConnectionTests {
    @Test func executeSendsTheRequestOnTheWireAndGivesTheResult() async throws {
        let result = SAH.GraphQL.ExecutionResult(data: .object(["board": .object(["name": .string("Work")])]))
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, executeResult: result) }
        defer { await tunnel.model.disconnectAtEnd() }

        let answer = try await tunnel.client.execute(
            sessionId: sessionId,
            document: boardQuery,
            variables: ["id": .string("board-1")],
            operationName: "Board"
        )

        #expect(answer == .object(["data": .object(["board": .object(["name": .string("Work")])])]))
        let expected = SAH.GraphQL.ExecuteRequest(
            sessionId: sessionId,
            query: boardQuery,
            variables: .object(["id": .string("board-1")]),
            operationName: "Board"
        )
        #expect(tunnel.agent.executeRequests.elements == [expected])
    }

    @Test func executeGivesTheGraphQLErrorsOfTheResultWithNoThrow() async throws {
        let result = SAH.GraphQL.ExecutionResult(errors: cursorExpiredErrors)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, executeResult: result) }
        defer { await tunnel.model.disconnectAtEnd() }

        let answer = try await tunnel.client.execute(sessionId: nil, document: boardQuery)

        #expect(answer == .object(["errors": .array(cursorExpiredErrors)]))
    }

    @Test func executeOnAClosedConnectionThrowsConnectionClosed() async throws {
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0) }
        await tunnel.model.disconnectAtEnd()

        await #expect(throws: SAHGraphQLError.connectionClosed) {
            try await tunnel.client.execute(sessionId: sessionId, document: boardQuery)
        }
        #expect(tunnel.agent.executeRequests.elements.isEmpty)
    }

    @Test func endpointsGivesTheListOfTheAgent() async throws {
        let list = [SAHEndpointFixtures.wireEndpoint]
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, endpointList: list) }
        defer { await tunnel.model.disconnectAtEnd() }

        let endpoints = try await tunnel.client.endpoints()

        #expect(endpoints == [SAHEndpointFixtures.clientEndpoint])
    }

    /// The client does not check the scope of a group: the server checks it
    /// for each call. So a group with a scope that this library does not
    /// know stays in the list, with its scope as the wire gave it.
    @Test func endpointsKeepsAGroupWithAScopeThatTheClientDoesNotKnow() async throws {
        let endpoint = SAH.GraphQL.Endpoint(
            name: SAH.GraphQL.oneEndpointName, version: "future:1,settings:2",
            schema: "type Query { future: Int settings: Int }",
            groups: [SAHEndpointFixtures.futureGroup, SAHEndpointFixtures.settingsGroup])
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, endpointList: [endpoint]) }
        defer { await tunnel.model.disconnectAtEnd() }

        let endpoints = try await tunnel.client.endpoints()

        #expect(endpoints.map(\.groups) == [[SAHEndpointFixtures.futureGroup, SAHEndpointFixtures.settingsGroup]])
    }

    @Test func endpointsWithASAHObjectSendsTheRequestAndGivesTheLiveList() async throws {
        let tunnel = try await RecordedTunnelConnection.make(
            initializeMeta: SAH.InitializeMeta(graphql: [initializeEndpoint]))
        defer { await tunnel.model.disconnectAtEnd() }

        let endpoints = try await tunnel.client.endpoints()

        #expect(endpoints == [SAHEndpointFixtures.clientEndpoint])
        #expect(tunnel.sentMethods.contains(SAH.GraphQL.Method.endpoints))
    }

    @Test func endpointsWithNoSAHObjectSendsTheRequest() async throws {
        let tunnel = try await RecordedTunnelConnection.make(initializeMeta: nil)
        defer { await tunnel.model.disconnectAtEnd() }

        let endpoints = try await tunnel.client.endpoints()

        #expect(endpoints == [SAHEndpointFixtures.clientEndpoint])
        #expect(tunnel.sentMethods.contains(SAH.GraphQL.Method.endpoints))
    }

    @Test func endpointsOnAClosedConnectionThrowsConnectionClosed() async throws {
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0) }
        await tunnel.model.disconnectAtEnd()

        await #expect(throws: SAHGraphQLError.connectionClosed) {
            try await tunnel.client.endpoints()
        }
    }

    @Test func subscribeSendsTheRequestWithANewSubscriptionId() async throws {
        let script = GraphQLSubscriptionScript(end: .complete)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }

        let subscriptionCount = 2
        for _ in 0..<subscriptionCount {
            _ = try await subscribeToChanges(on: tunnel.client).collect()
        }

        let requests = tunnel.agent.subscribeRequests.elements
        #expect(requests.count == subscriptionCount)
        let request = try #require(requests.first)
        #expect(request.sessionId == sessionId)
        #expect(request.query == changesSubscription)
        #expect(request.variables == .object(changesVariables))
        #expect(request.operationName == "Changes")
        #expect(Set(requests.map(\.subscriptionId)).count == requests.count)
    }

    @Test func subscribeGivesEachNextAndFinishesNormallyAtComplete() async throws {
        let script = GraphQLSubscriptionScript(events: [firstEvent, secondEvent], end: .complete)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }

        let (elements, error) = try await subscribeToChanges(on: tunnel.client).collect()

        #expect(
            elements == [
                .object(["data": .object(["changes": .object(["cursor": .string("c-1")])])]),
                .object(["data": .object(["changes": .object(["cursor": .string("c-2")])])]),
            ])
        #expect(error == nil)
        #expect(tunnel.agent.unsubscribes.elements.isEmpty)
    }

    @Test func aNextOfAnotherSubscriptionIdDoesNotReachTheStream() async throws {
        let script = GraphQLSubscriptionScript(events: [secondEvent], foreignEvents: [firstEvent], end: .complete)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }

        let (elements, error) = try await subscribeToChanges(on: tunnel.client).collect()

        #expect(elements == [.object(["data": .object(["changes": .object(["cursor": .string("c-2")])])])])
        #expect(error == nil)
    }

    @Test func theStreamThrowsTheGraphQLErrorsOfAnErrorNotification() async throws {
        let script = GraphQLSubscriptionScript(events: [firstEvent], end: .error(cursorExpiredErrors))
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }

        let (elements, error) = try await subscribeToChanges(on: tunnel.client).collect()

        #expect(elements.count == 1)
        #expect(error as? SAHGraphQLError == .graphQL(.array(cursorExpiredErrors)))
        #expect(tunnel.agent.unsubscribes.elements.isEmpty)
    }

    @Test func subscribeThrowsTheRefusalOfTheSubscribeRequestAtTheCall() async throws {
        let refusal = RequestError(code: .invalidParams, message: "the subscription id is in use")
        let script = GraphQLSubscriptionScript(refusal: refusal)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }

        let error = await #expect(throws: RequestError.self) {
            _ = try await subscribeToChanges(on: tunnel.client)
        }

        #expect(error?.code == .invalidParams)
    }

    @Test func theStreamThrowsConnectionClosedWhenTheConnectionCloses() async throws {
        let script = GraphQLSubscriptionScript(events: [firstEvent], end: .hold)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }
        var iterator = try await subscribeToChanges(on: tunnel.client).makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first != nil)

        await tunnel.agentConnection.close()

        var ending: (any Error)?
        do {
            _ = try await iterator.next()
        } catch {
            ending = error
        }
        #expect(ending as? SAHGraphQLError == .connectionClosed)
    }

    @Test func subscribeOnAClosedConnectionThrowsConnectionClosedAtTheCall() async throws {
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0) }
        await tunnel.model.disconnectAtEnd()

        await #expect(throws: SAHGraphQLError.connectionClosed) {
            _ = try await subscribeToChanges(on: tunnel.client)
        }
        #expect(tunnel.agent.subscribeRequests.elements.isEmpty)
    }

    /// The agent holds its answer, and the subscription is live only from the
    /// answer on. The caller writes as soon as `subscribe` returns, so a
    /// `subscribe` that returns before the answer loses the change.
    @Test func aWriteAfterSubscribeReturnsIsNeverLost() async throws {
        let answerGate = UpdateGate()
        let tunnel = try await TunnelConnection.make {
            GraphQLTunnelStubAgent(
                connection: $0, executeChange: firstEvent,
                subscription: GraphQLSubscriptionScript(answerGate: answerGate))
        }
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let client = tunnel.client
        let writing = Task {
            let changes = try await subscribeToChanges(on: client)
            _ = try await client.execute(sessionId: sessionId, document: addTaskMutation)
            return changes
        }
        try await tunnel.waitForTheSubscribeRequest()

        // The agent serves other calls while it holds the answer, and the
        // write does not come.
        _ = try await client.endpoints()
        #expect(tunnel.agent.executeRequests.elements.isEmpty)
        answerGate.open()

        // The agent sends the change before it answers the write, so the
        // stream has the change when the connection closes.
        let changes = try await writing.value
        await tunnel.model.disconnectAtEnd()
        let (elements, _) = await changes.collect()
        #expect(elements == [.object(["data": .object(["changes": .object(["cursor": .string("c-1")])])])])
    }

    @Test func aCancelledSubscribeThrowsAtOnceAndSendsUnsubscribeAfterTheAnswer() async throws {
        let answerGate = UpdateGate()
        let script = GraphQLSubscriptionScript(answerGate: answerGate)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let client = tunnel.client
        let subscribing = Task { try await subscribeToChanges(on: client) }
        try await tunnel.waitForTheSubscribeRequest()

        // The agent holds the answer, so only the cancel can end the call.
        subscribing.cancel()
        try await #require(throws: CancellationError.self) {
            _ = try await subscribing.value
        }
        _ = try await client.endpoints()
        #expect(tunnel.agent.unsubscribes.elements.isEmpty)

        answerGate.open()
        try await tunnel.expectUnsubscribeOfTheSubscription()
    }

    @Test func subscribeThrowsConnectionClosedWhenTheConnectionClosesBeforeTheAnswer() async throws {
        let answerGate = UpdateGate()
        let script = GraphQLSubscriptionScript(answerGate: answerGate)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let client = tunnel.client
        let subscribing = Task { try await subscribeToChanges(on: client) }
        try await tunnel.waitForTheSubscribeRequest()

        await tunnel.agentConnection.close()

        await #expect(throws: SAHGraphQLError.connectionClosed) {
            _ = try await subscribing.value
        }
    }

    @Test func aStoppedIterationSendsUnsubscribeWithTheSubscriptionId() async throws {
        let script = GraphQLSubscriptionScript(events: [firstEvent], end: .hold)
        let tunnel = try await TunnelConnection.make { GraphQLTunnelStubAgent(connection: $0, subscription: script) }
        defer { await tunnel.model.disconnectAtEnd() }
        let stream = try await subscribeToChanges(on: tunnel.client)

        // The caller reads one element, and then its task stops the
        // iteration.
        let (firstElements, firstContinuation) = AsyncStream<JSONValue>.makeStream()
        let reading = Task {
            for try await element in stream {
                firstContinuation.yield(element)
            }
        }
        var firstIterator = firstElements.makeAsyncIterator()
        #expect(await firstIterator.next() != nil)
        reading.cancel()
        firstContinuation.finish()

        try await tunnel.expectUnsubscribeOfTheSubscription()
    }
}
