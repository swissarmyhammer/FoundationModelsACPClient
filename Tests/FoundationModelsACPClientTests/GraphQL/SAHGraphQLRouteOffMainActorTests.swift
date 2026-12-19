import Dispatch
import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of the route of a `SAHGraphQLClient` call: the call finds the open
// connection of its `ConnectionModel` with no turn of the main actor.
//
// A host reads data on a detached task while its main thread draws a window.
// A call that needs the main actor to find its connection gives its result
// only when the main thread is free again, however fast the agent answers.
//
// Each test of a held main actor starts the call on a detached task, and then
// holds the main thread in a synchronous wait for the end of that call. With
// a call that needs the main actor, the wait can end only at its limit.

/// The longest time that a test holds the main actor for one call.
///
/// The call is one round trip to an agent in this process, which takes
/// milliseconds. The limit is the failure event of the hold: a test waits
/// that long only when the call needs the main actor, and then it fails.
private let mainActorHoldLimit: DispatchTimeInterval = .seconds(20)

/// The document of each query.
private let boardQuery = "query { board { name } }"

/// The document of each subscription.
private let changesSubscription = "subscription { changes { cursor } }"

/// Makes the `_sah/graphql/execute` answer of the board with a name.
///
/// - Parameter name: The name of the board.
/// - Returns: The answer.
private func boardResult(named name: String) -> SAH.GraphQL.ExecutionResult {
    SAH.GraphQL.ExecutionResult(data: .object(["board": .object(["name": .string(name)])]))
}

/// Makes the result that a client gives for ``boardResult(named:)``.
///
/// - Parameter name: The name of the board.
/// - Returns: The result.
private func boardAnswer(named name: String) -> JSONValue {
    .object(["data": .object(["board": .object(["name": .string(name)])])])
}

/// Runs a call on a detached task, and holds the main actor until the call
/// ended.
///
/// The main thread does no other work during the hold: the wait is
/// synchronous, so no job of the main actor runs.
///
/// - Parameter call: The call. It runs off the main actor.
/// - Returns: The task of the call, and whether the call ended during the
///   hold. `.timedOut` tells that the call waited for the main actor.
@MainActor
private func whileTheMainActorIsHeld<Value: Sendable>(
    _ call: @escaping @Sendable () async throws -> Value
) -> (call: Task<Value, any Error>, hold: DispatchTimeoutResult) {
    let ended = DispatchSemaphore(value: 0)
    let task = Task.detached {
        defer { ended.signal() }
        return try await call()
    }
    return (task, ended.wait(timeout: .now() + mainActorHoldLimit))
}

/// One agent of the tests, at the agent end of a connection of its own.
private struct ServedAgent {
    /// The agent.
    let agent: GraphQLTunnelStubAgent

    /// The agent side of the connection. The test holds it so the agent end
    /// of the pair outlives the test body.
    let agentConnection: AgentSideConnection

    /// The client end of the connection, for
    /// `ConnectionModel.connect(over:logger:requestTimeLimit:bufferLimits:client:)`.
    let clientEnd: InMemoryTransport

    /// Makes an agent that gives one board name for each
    /// `_sah/graphql/execute`.
    ///
    /// - Parameter boardName: The name of the board of the agent.
    /// - Returns: The agent, with the client end of its connection.
    /// - Throws: An issue when the factory of the agent did not run.
    static func make(boardName: String) async throws -> ServedAgent {
        let made = ThreadSafeBuffer<GraphQLTunnelStubAgent>()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await AgentSideConnection(
            stream: agentEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { connection in
            let agent = GraphQLTunnelStubAgent(
                connection: connection,
                executeResult: boardResult(named: boardName),
                endpointList: [SAHEndpointFixtures.wireEndpoint])
            made.append(agent)
            return agent
        }
        return ServedAgent(
            agent: try #require(made.elements.last), agentConnection: agentConnection, clientEnd: clientEnd)
    }
}

@MainActor
@Suite("The route of a SAHGraphQLClient call needs no turn of the main actor")
struct SAHGraphQLRouteOffMainActorTests {
    @Test func executeGivesItsResultWhileTheMainActorIsHeld() async throws {
        let served = try await ServedAgent.make(boardName: "Work")
        let model = ConnectionModel()
        _ = await model.connect(over: served.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let client = SAHGraphQLClient(connection: model)

        let (call, hold) = whileTheMainActorIsHeld {
            try await client.execute(sessionId: nil, document: boardQuery)
        }

        #expect(hold == .success, "The execute waited for the main actor")
        #expect(try await call.value == boardAnswer(named: "Work"))
    }

    @Test func endpointsGivesTheListWhileTheMainActorIsHeld() async throws {
        let served = try await ServedAgent.make(boardName: "Work")
        let model = ConnectionModel()
        _ = await model.connect(over: served.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let client = SAHGraphQLClient(connection: model)

        let (call, hold) = whileTheMainActorIsHeld {
            try await client.endpoints()
        }

        #expect(hold == .success, "The endpoints call waited for the main actor")
        #expect(try await call.value == [SAHEndpointFixtures.clientEndpoint])
    }

    @Test func subscribeGoesLiveWhileTheMainActorIsHeld() async throws {
        let served = try await ServedAgent.make(boardName: "Work")
        let model = ConnectionModel()
        _ = await model.connect(over: served.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let client = SAHGraphQLClient(connection: model)

        let (call, hold) = whileTheMainActorIsHeld {
            // The stream is the reader of the subscription, so the call
            // gives only the fact that the subscription is live.
            _ = try await client.subscribe(sessionId: nil, document: changesSubscription)
        }

        #expect(hold == .success, "The subscribe waited for the main actor")
        try await call.value
        #expect(served.agent.answeredSubscribes.elements.count == 1)
    }

    @Test func aCallWithNoOpenConnectionThrowsConnectionClosedWhileTheMainActorIsHeld() async throws {
        let served = try await ServedAgent.make(boardName: "Work")
        let model = ConnectionModel()
        let client = SAHGraphQLClient(connection: model)

        let beforeTheFirstConnect = whileTheMainActorIsHeld {
            try await client.execute(sessionId: nil, document: boardQuery)
        }
        #expect(beforeTheFirstConnect.hold == .success, "The execute waited for the main actor")
        await #expect(throws: SAHGraphQLError.connectionClosed) {
            try await beforeTheFirstConnect.call.value
        }

        _ = await model.connect(over: served.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        await model.disconnectAtEnd()

        let afterTheClose = whileTheMainActorIsHeld {
            try await client.execute(sessionId: nil, document: boardQuery)
        }
        #expect(afterTheClose.hold == .success, "The execute waited for the main actor")
        await #expect(throws: SAHGraphQLError.connectionClosed) {
            try await afterTheClose.call.value
        }
        #expect(served.agent.executeRequests.elements.isEmpty)
    }

    @Test func theNextCallAfterANewConnectUsesTheNewConnection() async throws {
        let first = try await ServedAgent.make(boardName: "First")
        let second = try await ServedAgent.make(boardName: "Second")
        let model = ConnectionModel()
        let client = SAHGraphQLClient(connection: model)
        _ = await model.connect(over: first.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        #expect(try await client.execute(sessionId: nil, document: boardQuery) == boardAnswer(named: "First"))

        await model.disconnectAtEnd()
        _ = await model.connect(over: second.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        // The main actor gets no turn between the connect and the call, so
        // the connect itself gave the new route.
        let (call, hold) = whileTheMainActorIsHeld {
            try await client.execute(sessionId: nil, document: boardQuery)
        }

        #expect(hold == .success, "The execute waited for the main actor")
        #expect(try await call.value == boardAnswer(named: "Second"))
        #expect(first.agent.executeRequests.elements.count == 1)
        #expect(second.agent.executeRequests.elements.count == 1)
    }

    @Test func theRouteHoldsTheConnectionAndTheSubscriptionsOfTheSameConnect() async throws {
        let first = try await ServedAgent.make(boardName: "First")
        let second = try await ServedAgent.make(boardName: "Second")
        let model = ConnectionModel()
        #expect(throws: SAHGraphQLError.connectionClosed) { try model.graphQLRoute() }

        let firstConnection = await model.connect(
            over: first.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        let firstRoute = try model.graphQLRoute()
        #expect(firstRoute.connection === firstConnection)
        #expect(firstRoute.subscriptions === model.extensionState(SAHGraphQLExtension.self)?.subscriptions)

        await model.disconnectAtEnd()
        #expect(throws: SAHGraphQLError.connectionClosed) { try model.graphQLRoute() }

        let secondConnection = await model.connect(
            over: second.clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        defer { await model.disconnectAtEnd() }
        let secondRoute = try model.graphQLRoute()
        #expect(secondRoute.connection === secondConnection)
        #expect(secondRoute.subscriptions === model.extensionState(SAHGraphQLExtension.self)?.subscriptions)
        #expect(secondRoute.subscriptions !== firstRoute.subscriptions)
    }
}
