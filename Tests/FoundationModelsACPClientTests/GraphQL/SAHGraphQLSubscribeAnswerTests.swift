import Foundation
import FoundationModelsACP
import Testing

import FoundationModelsACPClient

// The tests of the wait of `SAHGraphQLClient.subscribe` for the answer of the
// agent: its time limit, the cancel of the caller, and an answer that is no
// answer. Each test connects a `ConnectionModel` to a `GraphQLTunnelStubAgent`
// in this process, with no request time limit on the connection, and records
// each frame that the client writes. The time limit of the answer runs on a
// `ManualClock`, so no test reads the wall clock.

/// The document of each subscription.
private let changesSubscription = "subscription { changes { cursor } }"

/// The time limit of the subscribe answer in each test.
private let answerTimeLimit: Duration = .seconds(10)

/// The smallest step of the clock in the tests.
private let clockStep: Duration = .milliseconds(1)

/// The `data` member of the one result of a subscription.
private let changeData: JSONValue = .object(["changes": .object(["cursor": .string("c-1")])])

/// The one result of a subscription.
private let changeEvent = SAH.GraphQL.ExecutionResult(data: changeData)

/// One frame of the GraphQL tunnel that the client wrote, or the cancel of a
/// request.
private enum TunnelFrame: Hashable {
    /// `_sah/graphql/subscribe`, with the JSON-RPC id of the request and the
    /// subscription id.
    case subscribe(request: JSONValue, SAH.GraphQL.SubscriptionId)

    /// `$/cancel_request`, with the JSON-RPC id of the cancelled request.
    case cancelRequest(JSONValue)

    /// `_sah/graphql/unsubscribe`, with the subscription id.
    case unsubscribe(SAH.GraphQL.SubscriptionId)

    /// The members of a JSON-RPC frame that the tests read.
    private struct Wire: Decodable {
        /// The members of `params` that the tests read.
        struct Params: Decodable {
            /// The subscription id of a tunnel message.
            let subscriptionId: SAH.GraphQL.SubscriptionId?

            /// The request id of a `$/cancel_request`.
            let requestId: JSONValue?
        }

        /// The JSON-RPC id of a request.
        let id: JSONValue?

        /// The method of a request or a notification.
        let method: String?

        /// The params of the frame.
        let params: Params?
    }

    /// Reads one line that the client wrote.
    ///
    /// - Parameter line: The JSON-RPC frame.
    /// - Returns: The frame, or `nil` for each other message.
    init?(line: String) {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(line.utf8)) else {
            return nil
        }
        switch (wire.method, wire.id, wire.params?.subscriptionId, wire.params?.requestId) {
        case (SAH.GraphQL.Method.subscribe, let request?, let subscription?, _):
            self = .subscribe(request: request, subscription)
        case (SAH.GraphQL.Method.unsubscribe, _, let subscription?, _):
            self = .unsubscribe(subscription)
        case ("$/cancel_request", _, _, let request?):
            self = .cancelRequest(request)
        default:
            return nil
        }
    }
}

/// A connection model to a stub agent, with a manual clock for the time limit
/// of the subscribe answer, and a record of the frames that the client wrote.
@MainActor
private struct AnswerTunnel {
    /// The model of the client side.
    let model: ConnectionModel

    /// The agent of the other side.
    let agent: GraphQLTunnelStubAgent

    /// The agent side of the connection. The test holds it so the agent end
    /// of the pair outlives the test body.
    let agentConnection: AgentSideConnection

    /// The clock of the time limit of the subscribe answer.
    let clock = ManualClock()

    /// Each line that the client wrote to the agent end.
    private let lines: ThreadSafeBuffer<String>

    /// The client under test, over ``model``.
    var client: SAHGraphQLClient {
        SAHGraphQLClient(connection: model, subscribeAnswerTimeLimit: answerTimeLimit, clock: clock)
    }

    /// The frames of the GraphQL subscriptions that the client wrote, and the
    /// cancels of its requests, in wire order.
    var frames: [TunnelFrame] {
        lines.elements.compactMap(TunnelFrame.init(line:))
    }

    /// Connects a new model to a new stub agent, with no request time limit,
    /// and sends `initialize`.
    ///
    /// - Parameter script: What the agent does for each
    ///   `_sah/graphql/subscribe`.
    /// - Returns: The connection. Disconnect its model in a `defer` right
    ///   after the call, so the close runs also when the test body throws.
    /// - Throws: The error of the `initialize`, or an issue when the agent was
    ///   not made. Before it throws, the call disconnects the model.
    static func make(_ script: GraphQLSubscriptionScript) async throws -> AnswerTunnel {
        let lines = ThreadSafeBuffer<String>()
        let made = ThreadSafeBuffer<GraphQLTunnelStubAgent>()
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let recordedAgentEnd = FrameRecordingTransport(wrapping: agentEnd) { lines.append($0) }
        let agentConnection = await AgentSideConnection(stream: recordedAgentEnd, requestTimeLimit: .noLimit) {
            let agent = GraphQLTunnelStubAgent(connection: $0, subscription: script)
            made.append(agent)
            return agent
        }
        let model = ConnectionModel()
        _ = await model.connect(over: clientEnd, requestTimeLimit: .noLimit)
        do {
            _ = try await model.initialize(makeInitializeRequest())
            return AnswerTunnel(
                model: model, agent: try #require(made.elements.last), agentConnection: agentConnection, lines: lines)
        } catch {
            await model.disconnectAtEnd()
            throw error
        }
    }

    /// Starts a subscription on a new task.
    ///
    /// - Returns: The task of the call.
    func subscribe() -> Task<AsyncThrowingStream<JSONValue, any Error>, any Error> {
        let client = client
        return Task { try await client.subscribe(sessionId: nil, document: changesSubscription) }
    }

    /// Waits until the agent got the subscribe request and the client waits
    /// on the clock for the time limit of the answer. The close of the
    /// connection is the failure event.
    ///
    /// - Returns: The subscribe frame that the client wrote.
    /// - Throws: ``WaitEndedOnFailure`` when the connection closed first.
    func waitForTheHeldSubscribe() async throws -> TunnelFrame {
        try await waitUntil {
            !agent.subscribeRequests.elements.isEmpty && clock.sleeperCount == 1
        } orFailWhen: {
            model.state != .connected
        }
        return try #require(frames.first)
    }

    /// Waits until the client wrote this number of tunnel frames. The close
    /// of the connection is the failure event.
    ///
    /// - Parameter count: The number of frames.
    /// - Throws: ``WaitEndedOnFailure`` when the connection closed first.
    func waitForFrames(_ count: Int) async throws {
        try await waitUntil { frames.count >= count } orFailWhen: { model.state != .connected }
    }

    /// Makes one round trip to the agent, so each frame that the client wrote
    /// before the call reached the agent.
    ///
    /// - Throws: The error of the call.
    func roundTrip() async throws {
        _ = try await client.endpoints()
    }
}

extension TunnelFrame {
    /// The frames that tell the agent to give this subscribe request up: the
    /// cancel of the request, and the unsubscribe of its subscription.
    ///
    /// - Returns: The two frames, or no frame for a frame that is no
    ///   subscribe.
    fileprivate var givingUp: Set<TunnelFrame> {
        guard case .subscribe(let request, let subscription) = self else {
            return []
        }
        return [.cancelRequest(request), .unsubscribe(subscription)]
    }
}

@MainActor
@Suite("The subscribe answer of SAHGraphQLClient")
struct SAHGraphQLSubscribeAnswerTests {
    /// The agent never answers, and the connection has no request time limit:
    /// only the time limit of the subscribe answer can end the call.
    @Test func subscribeThrowsTimedOutAndTellsTheAgentWhenNoAnswerComesWithinTheLimit() async throws {
        let answerGate = UpdateGate()
        let tunnel = try await AnswerTunnel.make(GraphQLSubscriptionScript(answerGate: answerGate))
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let subscribing = tunnel.subscribe()
        let subscribe = try await tunnel.waitForTheHeldSubscribe()

        tunnel.clock.advance(by: answerTimeLimit)

        await #expect(throws: SAHGraphQLError.subscribeTimedOut) {
            _ = try await subscribing.value
        }
        // The agent still holds its answer, and it knows already.
        try await tunnel.waitForFrames(3)
        #expect(tunnel.frames.first == subscribe)
        #expect(Set(tunnel.frames.dropFirst()) == subscribe.givingUp)
        #expect(tunnel.agent.answeredSubscribes.elements.isEmpty)
        #expect(tunnel.clock.sleeperCount == 0)
    }

    @Test func theLimitDoesNotEndTheWaitBeforeItPassed() async throws {
        let answerGate = UpdateGate()
        let script = GraphQLSubscriptionScript(events: [changeEvent], answerGate: answerGate)
        let tunnel = try await AnswerTunnel.make(script)
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let subscribing = tunnel.subscribe()
        let subscribe = try await tunnel.waitForTheHeldSubscribe()

        // The agent answers one step of the clock before the limit.
        tunnel.clock.advance(by: answerTimeLimit - clockStep)
        answerGate.open()
        var changes = try await subscribing.value.makeAsyncIterator()

        // The result that the agent sent before its answer is in the stream,
        // and the limit ends nothing after the answer.
        #expect(try await changes.next() == .object(["data": changeData]))
        try await waitUntil { tunnel.clock.sleeperCount == 0 } orFailWhen: { tunnel.model.state != .connected }
        tunnel.clock.advance(by: clockStep)
        try await tunnel.roundTrip()
        #expect(tunnel.frames == [subscribe])
    }

    /// The agent ignores the cancel of the request and the unsubscribe, and
    /// answers after the limit. It got its one unsubscribe before the answer.
    @Test func anAnswerAfterTheLimitGetsNoSecondUnsubscribe() async throws {
        let answerGate = UpdateGate()
        let tunnel = try await AnswerTunnel.make(GraphQLSubscriptionScript(answerGate: answerGate))
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let subscribing = tunnel.subscribe()
        let subscribe = try await tunnel.waitForTheHeldSubscribe()
        tunnel.clock.advance(by: answerTimeLimit)
        await #expect(throws: SAHGraphQLError.subscribeTimedOut) {
            _ = try await subscribing.value
        }
        try await tunnel.waitForFrames(3)

        answerGate.open()
        try await waitUntil {
            !tunnel.agent.answeredSubscribes.elements.isEmpty
        } orFailWhen: {
            tunnel.model.state != .connected
        }
        try await tunnel.roundTrip()

        #expect(tunnel.frames.count == 3)
        #expect(Set(tunnel.frames.dropFirst()) == subscribe.givingUp)
        #expect(tunnel.agent.unsubscribes.elements.count == 1)
    }

    /// The agent holds its answer, so only the cancel can end the call, and
    /// the agent must learn of the cancel while it still holds the answer.
    @Test func aCancelledSubscribeThrowsAndTellsTheAgentAtOnce() async throws {
        let answerGate = UpdateGate()
        let tunnel = try await AnswerTunnel.make(GraphQLSubscriptionScript(answerGate: answerGate))
        defer { await tunnel.model.disconnectAtEnd() }
        defer { answerGate.open() }
        let subscribing = tunnel.subscribe()
        let subscribe = try await tunnel.waitForTheHeldSubscribe()

        subscribing.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await subscribing.value
        }
        try await tunnel.waitForFrames(3)
        #expect(tunnel.frames.first == subscribe)
        #expect(Set(tunnel.frames.dropFirst()) == subscribe.givingUp)
        #expect(tunnel.agent.answeredSubscribes.elements.isEmpty)
        #expect(tunnel.clock.sleeperCount == 0)
    }

    /// The agent started the subscription, and its answer is no
    /// `SubscribeResponse`: the call throws, and the agent gets the
    /// unsubscribe of the subscription that nobody reads.
    @Test func anAnswerThatDoesNotDecodeThrowsAndSendsUnsubscribe() async throws {
        let script = GraphQLSubscriptionScript(malformedAnswer: .string("started"))
        let tunnel = try await AnswerTunnel.make(script)
        defer { await tunnel.model.disconnectAtEnd() }

        await #expect(throws: DecodingError.self) {
            _ = try await tunnel.client.subscribe(sessionId: nil, document: changesSubscription)
        }

        try await tunnel.waitForFrames(2)
        try await tunnel.roundTrip()
        let subscribed = try #require(tunnel.agent.subscribeRequests.elements.first)
        #expect(tunnel.frames.count == 2)
        #expect(tunnel.frames.last == .unsubscribe(subscribed.subscriptionId))
        #expect(tunnel.agent.unsubscribes.elements == [subscribed.subscriptionId])
    }

    /// The agent refused the request, so it has no subscription to stop.
    @Test func aRefusedSubscribeSendsNoUnsubscribe() async throws {
        let refusal = RequestError(code: .invalidParams, message: "the document has no subscription")
        let tunnel = try await AnswerTunnel.make(GraphQLSubscriptionScript(refusal: refusal))
        defer { await tunnel.model.disconnectAtEnd() }

        await #expect(throws: RequestError.self) {
            _ = try await tunnel.client.subscribe(sessionId: nil, document: changesSubscription)
        }

        try await tunnel.roundTrip()
        #expect(tunnel.frames.count == 1)
        #expect(tunnel.agent.unsubscribes.elements.isEmpty)
        #expect(tunnel.clock.sleeperCount == 0)
    }
}
