import Foundation
import FoundationModelsACP
import FoundationModelsExtras
import FoundationModelsKanban
import GraphQL
import Testing

import FoundationModelsACPClient

// The tests of `SAHGraphQLEndpoint`: the one endpoint of the server, `sah`, as
// a `GraphQLEndpoint`, over the `_sah/graphql/*` tunnel of a connection.
//
// The kanban tests connect a `ConnectionModel` to an `EndpointTunnelAgent` in
// this process, over `InMemoryTransport.pair()`. The agent serves a real
// `KanbanGraph` over a new board in a temporary folder, as the one group of
// its endpoint `sah`. Each test sends one
// document through the tunnel endpoint and the same document to the
// `KanbanGraph` directly, and compares the two JSON texts. The other tests
// use the `GraphQLTunnelStubAgent`. No wait reads a clock or polls.

/// The session of each request.
private let sessionId = SessionId(rawValue: "session-1")

/// The Swift package that owns the kanban group.
private let kanbanOwner = "FoundationModelsKanban"

/// The person of the tests, on a device of the user, as the real tunnel gives
/// for a stdio connection. A mutation with no viewer and no tool run has no
/// known caller, and the gate of `KanbanGraph` refuses it with
/// `UNKNOWN_CALLER`.
private let personViewer = GraphQLViewer(clientId: "test-device", trust: .userDevice)

/// The mutation that makes the board.
private let initBoardMutation = "mutation InitBoard($input: InitBoardInput!) { initBoard(input: $input) { id } }"

/// The mutation that adds a task.
private let addTaskMutation = "mutation AddTask($input: AddTaskInput!) { addTask(input: $input) { id } }"

/// The query of the board of the session.
private let boardQuery = "query Board { board { id name } }"

/// The subscription to the changes of the board.
private let changesSubscription = "subscription Changes($after: String) { changes(after: $after) { cursor updates { id } } }"

/// The GraphQL errors of an `_sah/graphql/error`.
private let cursorExpiredErrors: [JSONValue] = [
    .object([
        "message": .string("The cursor expired."),
        "extensions": .object(["code": .string("CURSOR_EXPIRED")]),
    ])
]

/// A `KanbanGraph` over a new board, served by an in-process agent, and a
/// connection model to that agent.
@MainActor
private struct KanbanTunnel {
    /// The temporary folder of the board.
    let folder: URL

    /// The endpoint that the agent serves.
    let graph: KanbanGraph

    /// The model of the client side.
    let model: ConnectionModel

    /// The agent of the other side.
    let agent: EndpointTunnelAgent

    /// The client over ``model``.
    var client: SAHGraphQLClient {
        SAHGraphQLClient(connection: model)
    }

    /// Makes a board in a new temporary folder, and connects a model to an
    /// agent that serves its `KanbanGraph`.
    ///
    /// - Parameter viewer: The viewer that the agent gives with each call.
    ///   `initBoard` runs as ``personViewer``.
    /// - Returns: The tunnel. Call ``close()`` in a `defer` right after the
    ///   call, so the close runs also when the test body throws.
    /// - Throws: The error of the folder, of the endpoint or of `initBoard`.
    ///   Before it throws, the call closes what it made.
    static func make(viewer: GraphQLViewer) async throws -> KanbanTunnel {
        let folder = TestRunFolder.temporary
            .appending(path: "acp-client-endpoint-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let graph: KanbanGraph
        do {
            graph = try await TestKanbanHost.host.session(workingDirectory: folder, actor: "tester")
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        let made = ThreadSafeBuffer<EndpointTunnelAgent>()
        let model = await InProcessAgent.makeConnection(requestTimeLimit: inProcessRequestTimeLimit) { connection in
            let agent = EndpointTunnelAgent(connection: connection, endpoint: graph, owner: kanbanOwner, viewer: viewer)
            made.append(agent)
            return agent
        }
        do {
            let tunnel = KanbanTunnel(folder: folder, graph: graph, model: model, agent: try #require(made.elements.last))
            let response = try await graph.execute(
                query: initBoardMutation, variables: ["input": ["name": "Work"]], operationName: nil,
                viewer: personViewer)
            try #require(errorCodes(in: response) == [], "\(response)")
            return tunnel
        } catch {
            await model.disconnectAtEnd()
            await graph.close()
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// The endpoint `sah` of the session, through the tunnel.
    ///
    /// - Returns: The endpoint.
    /// - Throws: The error of ``SAHGraphQLClient/endpoint(sessionId:)``.
    func tunnelEndpoint() async throws -> SAHGraphQLEndpoint {
        try await client.endpoint(sessionId: sessionId)
    }

    /// Closes the connection and the endpoint, and removes the folder.
    func close() async {
        await model.disconnectAtEnd()
        await graph.close()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Connects a model to a new stub agent.
///
/// - Parameter makeAgent: Makes the agent from the agent side of the
///   connection.
/// - Returns: The model and the agent. Disconnect the model in a `defer`
///   right after the call.
/// - Throws: An issue when the factory did not run. Before it throws, the
///   call disconnects the model.
@MainActor
private func connectStub(
    _ makeAgent: @escaping @Sendable (AgentSideConnection) -> GraphQLTunnelStubAgent
) async throws -> (model: ConnectionModel, agent: GraphQLTunnelStubAgent) {
    let made = ThreadSafeBuffer<GraphQLTunnelStubAgent>()
    let model = await InProcessAgent.makeConnection(requestTimeLimit: inProcessRequestTimeLimit) { connection in
        let agent = makeAgent(connection)
        made.append(agent)
        return agent
    }
    do {
        return (model, try #require(made.elements.last))
    } catch {
        await model.disconnectAtEnd()
        throw error
    }
}

/// The `extensions.code` of each GraphQL error of a JSON response.
///
/// - Parameter text: The JSON text of the response.
/// - Returns: The codes, in order; an error with no code gives no entry.
private func errorCodes(in text: String) -> [String] {
    guard case .object(let response)? = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)),
        case .array(let errors)? = response["errors"]
    else {
        return []
    }
    return errors.compactMap { error in
        guard case .object(let error) = error,
            case .object(let extensions)? = error["extensions"],
            case .string(let code)? = extensions["code"]
        else {
            return nil
        }
        return code
    }
}

@MainActor
@Suite("SAHGraphQLEndpoint over an ACP connection")
struct SAHGraphQLEndpointTests {
    @Test func theEndpointHasTheNameVersionSchemaAndGroupsOfTheServer() async throws {
        let tunnel = try await KanbanTunnel.make(viewer: personViewer)
        defer { await tunnel.close() }

        let endpoint = try await tunnel.tunnelEndpoint()

        #expect(endpoint.name == SAH.GraphQL.oneEndpointName)
        #expect(endpoint.version == "kanban:\(tunnel.graph.version)")
        #expect(endpoint.version == tunnel.agent.oneEndpoint.version)
        #expect(endpoint.schema == tunnel.graph.schema)
        #expect(
            endpoint.groups == [
                SAH.GraphQL.Group(
                    name: tunnel.graph.name, scope: .sessionFolder, owner: kanbanOwner, version: tunnel.graph.version)
            ])
        #expect(endpoint.sessionId == sessionId)
    }

    /// Each group has its own scope, and the server checks it, so the
    /// endpoint states the scope of the composed endpoint of the host.
    @Test func theEndpointStatesTheServerScope() async throws {
        let tunnel = try await KanbanTunnel.make(viewer: personViewer)
        defer { await tunnel.close() }

        let endpoint = try await tunnel.tunnelEndpoint()

        #expect(endpoint.scope == .server)
    }

    /// The gate of the agent corrects the names of each call through the
    /// tunnel, so the client copy states no hints of its own.
    @Test func theEndpointStatesNoNameHints() async throws {
        let tunnel = try await KanbanTunnel.make(viewer: personViewer)
        defer { await tunnel.close() }

        let endpoint = try await tunnel.tunnelEndpoint()

        #expect(endpoint.nameHints.isEmpty)
    }

    @Test func aQueryGivesTheSameTextThroughTheTunnelAsKanbanGraphGives() async throws {
        let tunnel = try await KanbanTunnel.make(viewer: personViewer)
        defer { await tunnel.close() }
        let endpoint = try await tunnel.tunnelEndpoint()

        let direct = try await tunnel.graph.execute(
            query: boardQuery, variables: [:], operationName: "Board", viewer: nil)
        let throughTunnel = try await endpoint.execute(
            query: boardQuery, variables: [:], operationName: "Board", viewer: nil)

        #expect(errorCodes(in: direct) == [], "\(direct)")
        // The board id is a `kanban://` URI, so the texts are equal only
        // when the tunnel endpoint does not escape the slashes.
        #expect(direct.contains("kanban://"))
        #expect(throughTunnel == direct)
        #expect(tunnel.agent.sessionIds.elements == [sessionId])
    }

    @Test func aMutationThroughTheTunnelGivesOneSubscriptionEvent() async throws {
        let tunnel = try await KanbanTunnel.make(viewer: personViewer)
        defer { await tunnel.close() }
        let endpoint = try await tunnel.tunnelEndpoint()
        var direct = try await tunnel.graph.subscribe(
            query: changesSubscription, variables: [:], operationName: nil, viewer: nil
        ).makeAsyncIterator()
        var throughTunnel = try await endpoint.subscribe(
            query: changesSubscription, variables: [:], operationName: nil, viewer: nil
        ).makeAsyncIterator()

        // The subscription is live when `subscribe` returns, so it gets the
        // change of the mutation.
        let added = try await endpoint.execute(
            query: addTaskMutation, variables: ["input": ["title": "Write the tests"]], operationName: nil,
            viewer: nil)

        // A refused mutation gives no change, so the waits below would have
        // no end.
        try #require(errorCodes(in: added) == [], "\(added)")
        let tunnelEvent = try await throughTunnel.next()
        let directEvent = try await direct.next()
        #expect(tunnelEvent != nil)
        #expect(tunnelEvent == directEvent)
    }

    @Test func aServerWithNoEndpointSahThrowsUnknownEndpoint() async throws {
        let other = SAH.GraphQL.Endpoint(
            name: "kanban", version: "kanban:1", schema: "type Query { kanban: Int }",
            groups: [SAHEndpointFixtures.kanbanGroup])
        let (model, _) = try await connectStub { GraphQLTunnelStubAgent(connection: $0, endpointList: [other]) }
        defer { await model.disconnectAtEnd() }

        await #expect(throws: SAHGraphQLEndpointError.unknownEndpoint(name: SAH.GraphQL.oneEndpointName)) {
            try await SAHGraphQLClient(connection: model).endpoint(sessionId: sessionId)
        }
    }

    @Test func theViewerOfTheAgentDecidesTheWriterOfAMutationThroughTheTunnel() async throws {
        let agentPerson = GraphQLActor(id: "local/person-a", name: "Person A")
        let clientPerson = GraphQLActor(id: "local/person-b", name: "Person B")
        let tunnel = try await KanbanTunnel.make(viewer: GraphQLViewer(clientId: "client-1", actor: agentPerson))
        defer { await tunnel.close() }
        let endpoint = try await tunnel.tunnelEndpoint()

        // The client gives a different person. The agent must not use it.
        let added = try await endpoint.execute(
            query: addTaskMutation, variables: ["input": ["title": "Write the tests"]], operationName: nil,
            viewer: GraphQLViewer(clientId: "other", actor: clientPerson))
        #expect(errorCodes(in: added) == [], "\(added)")

        // The newest change of the board is the addTask of the tunnel call.
        let historyQuery = "query History { board { history(first: 1) { items { actor { name aliases } } } } }"
        let history = try await tunnel.graph.execute(
            query: historyQuery, variables: [:], operationName: "History", viewer: nil)
        #expect(errorCodes(in: history) == [], "\(history)")
        guard case .object(let response)? = try? JSONDecoder().decode(JSONValue.self, from: Data(history.utf8)),
            case .object(let data)? = response["data"],
            case .object(let board)? = data["board"],
            case .object(let page)? = board["history"],
            case .array(let items)? = page["items"],
            case .object(let change)? = items.first,
            case .object(let actor)? = change["actor"]
        else {
            Issue.record("The history has no actor: \(history)")
            return
        }
        #expect(actor["name"] == .string(agentPerson.name), "\(history)")
        #expect(actor["aliases"] == .array([.string(agentPerson.id)]), "\(history)")
        #expect(actor["name"] != .string(clientPerson.name))
        #expect(actor["name"] != .string("tester"))
    }

    @Test func anEndpointWithNoSessionSendsNoSession() async throws {
        let list = [SAHEndpointFixtures.wireEndpoint]
        let result = SAH.GraphQL.ExecutionResult(data: .object(["settings": .number(1)]))
        let (model, agent) = try await connectStub {
            GraphQLTunnelStubAgent(connection: $0, executeResult: result, endpointList: list)
        }
        defer { await model.disconnectAtEnd() }

        let endpoint = try await SAHGraphQLClient(connection: model).endpoint(sessionId: nil)
        let answer = try await endpoint.execute(query: "{ settings }", variables: [:], operationName: nil, viewer: nil)

        #expect(endpoint.sessionId == nil)
        #expect(answer == #"{"data":{"settings":1}}"#)
        #expect(agent.executeRequests.elements.map(\.sessionId) == [nil])
    }

    @Test func aRefusedSubscriptionThrowsAtTheCall() async throws {
        let list = [SAHEndpointFixtures.wireEndpoint]
        let refusal = RequestError(code: .invalidParams, message: "the subscription id is in use")
        let (model, _) = try await connectStub {
            GraphQLTunnelStubAgent(
                connection: $0, endpointList: list, subscription: GraphQLSubscriptionScript(refusal: refusal))
        }
        defer { await model.disconnectAtEnd() }
        let endpoint = try await SAHGraphQLClient(connection: model).endpoint(sessionId: sessionId)

        let error = await #expect(throws: RequestError.self) {
            _ = try await endpoint.subscribe(
                query: changesSubscription, variables: [:], operationName: nil, viewer: nil)
        }

        #expect(error?.code == .invalidParams)
    }

    @Test func anErrorNotificationGivesOneLastResponseWithTheErrors() async throws {
        let list = [SAHEndpointFixtures.wireEndpoint]
        let event = SAH.GraphQL.ExecutionResult(data: .object(["changes": .object(["cursor": .string("c/1")])]))
        let script = GraphQLSubscriptionScript(events: [event], end: .error(cursorExpiredErrors))
        let (model, _) = try await connectStub {
            GraphQLTunnelStubAgent(connection: $0, endpointList: list, subscription: script)
        }
        defer { await model.disconnectAtEnd() }
        let endpoint = try await SAHGraphQLClient(connection: model).endpoint(sessionId: sessionId)

        let (elements, error) = try await endpoint.subscribe(
            query: changesSubscription, variables: ["after": "c/0"], operationName: nil, viewer: nil
        ).collect()

        #expect(
            elements == [
                #"{"data":{"changes":{"cursor":"c/1"}}}"#,
                #"{"errors":[{"extensions":{"code":"CURSOR_EXPIRED"},"message":"The cursor expired."}]}"#,
            ])
        #expect(error == nil)
    }
}
