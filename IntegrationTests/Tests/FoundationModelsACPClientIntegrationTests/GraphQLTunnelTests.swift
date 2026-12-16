import Foundation
import FoundationModelsACP
import FoundationModelsACPClient
import Testing

// The integration tests of `SAHGraphQLClient` over a real ACP connection to
// the real GraphQL tunnel (`GraphQLTunnel`) of FoundationModelsACPAgent.
//
// The agent is `RoutedACPAgent` in the `graphql-tunnel-server` process, over
// its stdio. It uses the stub model path, so it loads no model. The agent
// lists one endpoint, `sah`: its composed schema, with one group for each
// root field. Each call runs on it, and names no endpoint. A session tool
// factory gives each session the group `probe` (the small `ProbeEndpoint` of
// the `LiveAgentServer` package):
//
// - The query `{ probe { echo(word:) } }` gives the JSON text of the
//   variables that the endpoint got.
// - The feed `probeEvent` gives `{"data":{"probeEvent":1}}` and the next
//   numbers, as many as the `events` argument tells, and then ends, unless
//   `holds` is `true`.
// - The feed with `watchesCancellations` gives the event number 0, and then
//   the event number -1 each time the server cancels another stream of the
//   endpoint.
//
// The session tool factory of the agent for FoundationModelsKanban gives the
// group `kanban` (`KanbanGraph`) over the board of the workspace. The kanban
// tests reach the endpoint `sah` as a `GraphQLEndpoint` with
// `SAHGraphQLClient.endpoint(sessionId:)`, and select the group with its root
// field, for example `{ kanban { board { name } } }`.
//
// The group `sessions` needs no session: the agent holds its endpoint. The
// test of the follow of the session lists changes a stored session through
// that group on a server process that opened no session.
//
// The tests use the public API of the library only. No wait reads a clock or
// polls: each wait reads a stream or observable state, and the close of the
// connection ends each stream.

/// The prefix of the name of the temporary directory of each test.
private let temporaryDirectoryPrefix = "acp-client-graphql-integration"

/// The client name that each test gives in `initialize`.
private let clientName = "acp-client-graphql-integration-test"

/// The name of the probe group of the endpoint `sah`.
private let probeGroup = "probe"

/// The document of each probe query. The agent checks it against the schema
/// of `sah`, and gives the probe endpoint the part of the group `probe`.
private let probeQuery = "query($word: String) { probe { echo(word: $word) } }"

/// The document of each probe subscription: the feed `probeEvent` of the
/// group `probe`. The agent gives the probe endpoint only the arguments whose
/// variables the document reads.
private let probeSubscription = """
    subscription($events: Int, $holds: Boolean, $watchesCancellations: Boolean) {
      probeEvent(events: $events, holds: $holds, watchesCancellations: $watchesCancellations)
    }
    """

/// The mutation that makes the board of the session, with the name `Work`.
private let initBoardDocument = #"mutation { kanban { initBoard(input: {name: "Work"}) { id } } }"#

/// The prompt of the turn of a stored session.
private let storedPrompt = "Keep this session"

/// The mutation of the group `sessions` that changes one stored session.
///
/// - Parameters:
///   - field: The field of the group, `trash` or `restore`.
///   - sessionId: The session to change.
/// - Returns: The document.
private func sessionMutation(_ field: String, of sessionId: SessionId) -> String {
    #"mutation { sessions { \#(field)(input: {id: "\#(sessionId.rawValue)"}) { __typename } } }"#
}

/// One event of the probe feed.
///
/// - Parameter number: The number that the event holds.
/// - Returns: The response of the event.
private func probeEvent(_ number: Int) -> JSONValue {
    .object(["data": .object(["probeEvent": .number(Double(number))])])
}

/// The first event of a watching stream.
private let watchingEvent = probeEvent(0)

/// The event of a watching stream when the server cancels another stream.
private let cancelledEvent = probeEvent(-1)

/// The `graphql-tunnel-server` process, and a connection model with one open
/// session on it.
@MainActor
private struct TunnelAgent {
    /// The temporary directory of the test.
    let root: URL

    /// The server process.
    let process: AgentProcess

    /// The connection model of the client side.
    let model: ConnectionModel

    /// The session that each probe call names: the group `probe` has the
    /// scope of a session folder, so a call needs a session.
    let sessionId: SessionId

    /// The client under test, over ``model``.
    var client: SAHGraphQLClient {
        SAHGraphQLClient(connection: model)
    }

    /// Builds and starts the server, connects a model to it, initializes the
    /// connection and opens one session.
    ///
    /// - Returns: The running agent. Call ``stop()`` in a `defer` right after
    ///   the call, so the close runs also when the test body throws.
    /// - Throws: The error of the build, of the start, or of a request.
    ///   Before it throws, the call stops what it started.
    static func start() async throws -> TunnelAgent {
        let root = try IntegrationTemporaryDirectory.make(prefix: temporaryDirectoryPrefix)
        let (process, workspace) = try await startProcess(in: root)
        let model = ConnectionModel(coalescingCadence: .zero)
        // A real agent process answers each request after its own work, and
        // no source names a bound for that work, so the connection states no
        // limit; the close of the agent process ends a request that waits.
        _ = await model.connect(over: process.transport, requestTimeLimit: .noLimit)
        do {
            _ = try await model.initialize(.integrationTest(clientName: clientName))
            let session = try await model.newSession(NewSessionRequest(cwd: AbsolutePath(rawValue: workspace.path)))
            return TunnelAgent(root: root, process: process, model: model, sessionId: session.id)
        } catch {
            await model.disconnectAtEnd()
            process.shutdown()
            throw error
        }
    }

    /// Opens one session on a server process of its own, runs one turn in
    /// it, and stops that process. `session/list` gives only a session that
    /// had a prompt. The session stays in the state under `root`, so a later
    /// server over `root` lists it and has no open session.
    ///
    /// - Parameter root: The temporary directory of the test.
    /// - Returns: The id of the stored session.
    /// - Throws: The error of the build, of the start, or of a request.
    static func storeSession(in root: URL) async throws -> SessionId {
        let (process, workspace) = try await startProcess(in: root)
        defer { process.shutdown() }
        let model = try await connectedModel(over: process.transport, clientName: clientName)
        defer { await model.disconnectAtEnd() }
        let session = try await model.newSession(NewSessionRequest(cwd: AbsolutePath(rawValue: workspace.path)))
        _ = try await session.prompt([.text(TextContent(text: storedPrompt))])
        // The stub model answers a prompt with the prompt itself.
        try await waitUntil(
            { isIdle(session) && agentText(in: session).contains(storedPrompt) },
            orFailWhen: { model.state != .connected },
            expecting: "the end of the turn of the stored session")
        return session.sessionId
    }

    /// Makes the workspace in a temporary directory, and builds and starts
    /// the server over it. No connection is on the process yet.
    ///
    /// - Parameter root: The temporary directory of the test.
    /// - Returns: The server process, and the workspace of its sessions.
    /// - Throws: The error of the directory creation, of the build, or of the
    ///   start of the process.
    static func startProcess(in root: URL) async throws -> (process: AgentProcess, workspace: URL) {
        let workspace = try IntegrationTemporaryDirectory.makeWorkspace(in: root)
        let process = try await LiveAgentServerBuild(rootDirectory: root)
            .startServer(LiveAgentServerBuild.graphQLTunnelServer, workspace: workspace)
        return (process, workspace)
    }

    /// Closes the connection, stops the server process, and removes the
    /// temporary directory.
    func stop() async {
        await model.disconnectAtEnd()
        process.shutdown()
        try? FileManager.default.removeItem(at: root)
    }

    /// Starts one subscription on the probe endpoint.
    ///
    /// - Parameter variables: The variables of the subscription.
    /// - Returns: The stream of the subscription.
    /// - Throws: The error of a subscription that did not start.
    func subscribeToProbe(
        _ variables: [String: JSONValue]
    ) async throws -> AsyncThrowingStream<JSONValue, any Error> {
        try await client.subscribe(sessionId: sessionId, document: probeSubscription, variables: variables)
    }
}

/// One raw `initialize` exchange on the stdio of a server, with no connection
/// model. The test writes the request frame itself, so the frame can be in
/// the pipe before the agent sets its role.
private enum RawInitialize {
    /// The JSON-RPC id of the request.
    static let requestId: JSONValue = .number(1)

    /// One JSON-RPC request frame of the `initialize` method.
    private struct RequestFrame: Encodable {
        /// The JSON-RPC version.
        let jsonrpc: String

        /// The id of the request.
        let id: JSONValue

        /// The method name.
        let method: String

        /// The params of the request.
        let params: InitializeRequest
    }

    /// A response frame with the id of the request that has no `result`.
    struct MissingResult: Error, CustomStringConvertible {
        /// The response frame.
        let frame: JSONValue

        /// The response frame, as the reason of the failure.
        var description: String {
            "the initialize response has no result: \(frame)"
        }
    }

    /// Encodes the request frame, with the `initialize` request of an
    /// integration test.
    ///
    /// - Returns: The NDJSON frame.
    /// - Throws: An encoding failure.
    static func makeRequestFrame() throws -> Data {
        try NDJSONCodec.encode(
            RequestFrame(
                jsonrpc: "2.0", id: requestId, method: "initialize",
                params: .integrationTest(clientName: clientName)))
    }

    /// Reads the frames of a transport until the response to the request
    /// comes, and decodes its result.
    ///
    /// - Parameter transport: The transport of the server process.
    /// - Returns: The decoded result, or `nil` when the frames end with no
    ///   response.
    /// - Throws: ``MissingResult`` for an error response, the error of the
    ///   transport, or a decoding failure.
    static func response(from transport: any ACPTransport) async throws -> InitializeResponse? {
        for try await frame in NDJSONCodec.frames(from: transport.bytes, logger: .disabled) {
            guard case .message(.object(let message)) = frame, message["id"] == requestId else {
                continue
            }
            guard let result = message["result"] else {
                throw MissingResult(frame: .object(message))
            }
            return try JSONDecoder().decode(InitializeResponse.self, from: JSONEncoder().encode(result))
        }
        return nil
    }
}

/// Reads each element of a stream until it ends.
///
/// This function is a copy of `AsyncThrowingStream.collect()` in
/// `Tests/FoundationModelsACPClientTests/AsyncThrowingStreamCollection.swift`
/// of the root package. If you change one copy, change the other copy also.
/// The two test targets cannot share one function. This package gets only the
/// library product and the ACP wire from the root package, and a test target
/// cannot be a dependency of another package. A shared function must thus go
/// into the library as public API, or into a new test-support product. The
/// library does not keep test helpers, and a new product changes the package
/// boundary. Thus each test target keeps its own copy.
///
/// - Parameter stream: The stream.
/// - Returns: The elements, and the error that ended the stream, or `nil` for
///   a normal finish.
private func collect(
    _ stream: AsyncThrowingStream<JSONValue, any Error>
) async -> (elements: [JSONValue], error: (any Error)?) {
    var elements: [JSONValue] = []
    do {
        for try await element in stream {
            elements.append(element)
        }
        return (elements, nil)
    } catch {
        return (elements, error)
    }
}

/// Reads the next element of a stream.
///
/// - Parameter iterator: The iterator of the stream.
/// - Returns: The element, `nil` at the normal finish, or the error that
///   ended the stream.
private func nextResult(
    of iterator: inout AsyncThrowingStream<JSONValue, any Error>.AsyncIterator
) async -> Result<JSONValue?, any Error> {
    do {
        return .success(try await iterator.next())
    } catch {
        return .failure(error)
    }
}

/// The error that ended a stream, from the result of one read.
///
/// - Parameter result: The result of the read.
/// - Returns: The error, or `nil` for an element or a normal finish.
private func endingError(of result: Result<JSONValue?, any Error>) -> (any Error)? {
    guard case .failure(let error) = result else {
        return nil
    }
    return error
}

/// The `extensions.code` of each GraphQL error of a result.
///
/// - Parameter result: The result.
/// - Returns: The codes, in order; an error with no code gives no entry.
private func errorCodes(of result: JSONValue) -> [String] {
    guard case .object(let response) = result, case .array(let items)? = response["errors"] else {
        return []
    }
    return codes(of: items)
}

/// The `extensions.code` of each GraphQL error of a JSON response text.
///
/// - Parameter text: The JSON text of the response.
/// - Returns: The codes, in order; an error with no code gives no entry.
private func graphQLErrorCodes(inResponse text: String) -> [String] {
    guard let result = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else {
        return []
    }
    return errorCodes(of: result)
}

/// The `extensions.code` of each GraphQL error of an `errors` array.
///
/// - Parameter items: The GraphQL errors.
/// - Returns: The codes, in order; an error with no code gives no entry.
private func codes(of items: [JSONValue]) -> [String] {
    items.compactMap { item in
        guard case .object(let error) = item,
            case .object(let extensions)? = error["extensions"],
            case .string(let code)? = extensions["code"]
        else {
            return nil
        }
        return code
    }
}

/// Reads one string at a path of keys in a JSON response text.
///
/// - Parameters:
///   - keys: The keys from the top object down.
///   - text: The JSON text of the response.
/// - Returns: The string, or `nil` when the path has no string.
private func string(at keys: [String], inResponse text: String) -> String? {
    var value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    for key in keys {
        guard case .object(let object)? = value else {
            return nil
        }
        value = object[key]
    }
    guard case .string(let string)? = value else {
        return nil
    }
    return string
}

@MainActor
@Suite("SAHGraphQLClient against the GraphQL tunnel of a real agent", .graphQLTunnelServerBuilt)
struct GraphQLTunnelTests {
    @Test func executeReachesTheProbeEndpointThroughTheTunnel() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }

        let result = try await agent.client.execute(
            sessionId: agent.sessionId, document: probeQuery, variables: ["word": .string("hello")])

        // The echo is the JSON text of the whole variables map that the probe
        // endpoint got. The composed endpoint `sah` of FoundationModelsMultitool
        // gives a group only the variables that its part of the document reads
        // (`PackageDocument`), and `probeQuery` reads each variable of this
        // call. Thus the map is exactly the map of the client.
        let echo = JSONValue.string(#"{"word":"hello"}"#)
        #expect(result == .object(["data": .object(["probe": .object(["echo": echo])])]))
    }

    @Test func endpointsListsTheOneEndpointSahWithTheProbeGroupAndItsScope() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }

        let endpoints = try await agent.client.endpoints()

        #expect(endpoints.map(\.name) == [SAH.GraphQL.oneEndpointName])
        let probe = try #require(endpoints.first?.groups.first { $0.name == probeGroup })
        #expect(probe.scope == .sessionFolder)
        #expect(probe.version == "1")
    }

    @Test func subscribeGivesEachEventAndFinishesNormallyAtComplete() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }
        let eventCount = 3

        let (elements, error) = try await collect(agent.subscribeToProbe(["events": .number(Double(eventCount))]))

        let expected = (1...eventCount).map(probeEvent)
        #expect(elements == expected)
        #expect(error == nil)
    }

    @Test func aStoppedIterationStopsTheSubscriptionOnTheServer() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }
        var watcher = try await agent.subscribeToProbe(["watchesCancellations": .bool(true)]).makeAsyncIterator()
        let watching = await nextResult(of: &watcher)
        #expect(try watching.get() == watchingEvent)

        // The caller reads one event of a held subscription, and then its
        // task stops the iteration.
        let held = try await agent.subscribeToProbe(["events": .number(1), "holds": .bool(true)])
        let (firstEvents, firstContinuation) = AsyncStream<JSONValue>.makeStream()
        let reading = Task {
            for try await event in held {
                firstContinuation.yield(event)
            }
        }
        var firstIterator = firstEvents.makeAsyncIterator()
        #expect(await firstIterator.next() != nil)
        reading.cancel()
        firstContinuation.finish()

        // The server cancels the held stream when the unsubscribe comes, and
        // the watcher then gives its event. The close of the connection also
        // ends this wait. No other event tells that the unsubscribe will
        // never come, so this wait is a known limit of rule T1: it hangs when
        // the client sends no unsubscribe.
        let cancelled = await nextResult(of: &watcher)
        #expect(try cancelled.get() == cancelledEvent)
    }

    @Test func aClosedConnectionThrowsConnectionClosed() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }
        var held = try await agent.subscribeToProbe(["events": .number(1), "holds": .bool(true)]).makeAsyncIterator()
        let first = await nextResult(of: &held)
        #expect(try first.get() != nil)

        await agent.model.disconnectAtEnd()

        let ending = await nextResult(of: &held)
        #expect(endingError(of: ending) as? SAHGraphQLError == .connectionClosed)
    }

    // MARK: - The follow of the session lists

    // The model loads its lists on a server that opened no session, and then
    // a mutation of the group `sessions` changes a stored session behind the
    // model. The lists show each change only when the model follows the feed
    // `sessionsChanged`. The load of the follow itself can give the first
    // change, but that load ended when the lists show it, so only the
    // subscription can give the second one. A follow that does not start has
    // no event that ends the wait, so the time limit ends the test.
    @Test(.timeLimit(.minutes(2)))
    func theSessionListsFollowChangesWithNoSessionOpen() async throws {
        let root = try IntegrationTemporaryDirectory.make(prefix: temporaryDirectoryPrefix)
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try await TunnelAgent.storeSession(in: root)
        let (process, _) = try await TunnelAgent.startProcess(in: root)
        defer { process.shutdown() }
        let model = try await connectedModel(over: process.transport, clientName: clientName)
        defer { await model.disconnectAtEnd() }
        let client = SAHGraphQLClient(connection: model)
        let closed: @MainActor () -> Bool = { model.state != .connected }

        try await model.refreshSessions()
        try await model.refreshTrashedSessions()
        #expect(model.openSessions.isEmpty)
        #expect(model.sessions.map(\.sessionId) == [stored])

        let trashed = try await client.execute(sessionId: nil, document: sessionMutation("trash", of: stored))
        #expect(errorCodes(of: trashed) == [], "\(trashed)")
        try await waitUntil(
            { model.sessions.isEmpty && model.trashedSessions.map(\.id) == [stored] }, orFailWhen: closed,
            expecting: "the session in the Trash list")

        let restored = try await client.execute(sessionId: nil, document: sessionMutation("restore", of: stored))
        #expect(errorCodes(of: restored) == [], "\(restored)")
        try await waitUntil(
            { model.trashedSessions.isEmpty && model.sessions.map(\.sessionId) == [stored] }, orFailWhen: closed,
            expecting: "the session in the session list")
    }

    // MARK: - The start-up of the server

    // The test writes `initialize` into the stdin of the server immediately
    // after the process starts, before the agent can set its role. The
    // agent must serve that frame, and must not answer `methodNotFound`. A
    // subprocess cannot make this order deterministic, so this check can
    // pass also when the defect is present. The deterministic test is
    // `InboundBeforeRoleTests` of FoundationModelsACP.
    @Test func anInitializeWrittenAtTheProcessStartGetsAnInitializeResponse() async throws {
        let root = try IntegrationTemporaryDirectory.make(prefix: temporaryDirectoryPrefix)
        defer { try? FileManager.default.removeItem(at: root) }
        let (process, _) = try await TunnelAgent.startProcess(in: root)
        defer { process.shutdown() }

        try await process.transport.write(RawInitialize.makeRequestFrame())
        let response = try #require(try await RawInitialize.response(from: process.transport))

        #expect(response.protocolVersion == ACPClient.supportedProtocolVersion)
    }

    // MARK: - The endpoint sah as a GraphQLEndpoint

    @Test func theEndpointIsTheOneEndpointSahOfTheAgent() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }

        let endpoint = try await agent.client.endpoint(sessionId: agent.sessionId)

        #expect(endpoint.name == SAH.GraphQL.oneEndpointName)
        #expect(endpoint.groups.map(\.name).contains("kanban"))
        #expect(endpoint.sessionId == agent.sessionId)
    }

    // The agent gives the trust `userDevice` to a connection with no
    // connection header, as this stdio connection is. Only an HTTP
    // connection with no device token is `external`, so this test cannot
    // check `UNREACHABLE_BOARD`. `SAHGraphQLEndpointTests` of the unit tests
    // checks it with an agent that gives an `external` viewer.
    @Test func theKanbanGroupReadsAndWritesTheBoardOfItsSession() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }
        let sah = try await agent.client.endpoint(sessionId: agent.sessionId)

        let made = try await sah.execute(query: initBoardDocument, variables: [:], operationName: nil, viewer: nil)
        let own = try await sah.execute(
            query: "{ kanban { board { name } } }", variables: [:], operationName: nil, viewer: nil)

        #expect(graphQLErrorCodes(inResponse: made) == [], "\(made)")
        #expect(own == #"{"data":{"kanban":{"board":{"name":"Work"}}}}"#)
    }

    @Test func aKanbanMutationGivesOneSubscriptionEvent() async throws {
        let agent = try await TunnelAgent.start()
        defer { await agent.stop() }
        let sah = try await agent.client.endpoint(sessionId: agent.sessionId)
        _ = try await sah.execute(query: initBoardDocument, variables: [:], operationName: nil, viewer: nil)
        let read = try await sah.execute(
            query: "{ kanban { board { cursor } } }", variables: [:], operationName: nil, viewer: nil)
        let cursor = try #require(string(at: ["data", "kanban", "board", "cursor"], inResponse: read), "\(read)")

        // `add` is the standard field of the group `kanban` for `addTask`.
        // The document states `priority`, because the gate of `sah` refuses an
        // `add` without it with `GATE_CANNOT_CHECK`: the type of the field is
        // a custom scalar (FoundationModelsACPAgent card ^yw97563).
        let added = try await sah.execute(
            query: #"mutation { kanban { add(input: {title: "Write the tests", priority: "normal"}) { id } } }"#,
            variables: [:], operationName: nil, viewer: nil)
        let addedId = try #require(string(at: ["data", "kanban", "add", "id"], inResponse: added), "\(added)")
        // The subscription starts from the cursor before the mutation, so its
        // first event is the change of the mutation, with no race. The feed of
        // the group `kanban` is the root field `kanbanChanged`.
        var changes = try await sah.subscribe(
            query: #"subscription { kanbanChanged(after: "\#(cursor)") { updates { id } } }"#, variables: [:],
            operationName: nil, viewer: nil
        ).makeAsyncIterator()
        let event = try #require(try await changes.next())

        #expect(event.contains(addedId), "\(event)")
        #expect(graphQLErrorCodes(inResponse: event) == [], "\(event)")
    }
}
