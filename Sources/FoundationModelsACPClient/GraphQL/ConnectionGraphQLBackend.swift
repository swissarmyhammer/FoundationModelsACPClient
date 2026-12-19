import Foundation
import FoundationModelsACP
import Synchronization

/// The calls that a ``SAHGraphQLClient`` gives to the place that answers
/// them: a stub handler, or an ACP connection.
protocol SAHGraphQLBackend: Sendable {
    /// Runs a query or a mutation.
    ///
    /// - Parameter request: The operation.
    /// - Returns: The GraphQL result, with its `data` and `errors` members.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` for a lost connection,
    ///   or another error of the backend.
    func execute(_ request: SAHGraphQLClient.Request) async throws -> JSONValue

    /// Starts a subscription, and waits until it is live.
    ///
    /// - Parameter request: The subscription operation.
    /// - Returns: The stream of the GraphQL results of the live subscription.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` for a lost connection,
    ///   ``SAHGraphQLError/subscribeTimedOut`` for an answer that did not
    ///   come within the time limit, `CancellationError` for a cancelled
    ///   caller, or the error of a subscription that did not start.
    func subscribe(_ request: SAHGraphQLClient.Request) async throws -> AsyncThrowingStream<JSONValue, any Error>

    /// Lists the endpoints.
    ///
    /// - Returns: The endpoints.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` for a lost connection,
    ///   or another error of the backend.
    func endpoints() async throws -> [SAHGraphQLClient.Endpoint]
}

/// The backend of a ``SAHGraphQLClient`` over a stub handler.
struct StubGraphQLBackend: SAHGraphQLBackend {
    /// The handler that answers each call.
    let stub: any SAHGraphQLStubHandler

    func execute(_ request: SAHGraphQLClient.Request) async throws -> JSONValue {
        try await stub.execute(request)
    }

    func subscribe(_ request: SAHGraphQLClient.Request) async throws -> AsyncThrowingStream<JSONValue, any Error> {
        try await stub.subscribe(request)
    }

    func endpoints() async throws -> [SAHGraphQLClient.Endpoint] {
        try await stub.endpoints()
    }
}

/// The open connection of a ``ConnectionModel``, with the GraphQL
/// subscriptions and the diagnostic sink of that connection.
struct SAHGraphQLRoute: Sendable {
    /// The open connection.
    let connection: ClientSideConnection

    /// The GraphQL subscriptions of ``connection``.
    let subscriptions: SAHGraphQLSubscriptions

    /// The diagnostic sink of ``connection``; never stdout.
    let logger: ACPLogger
}

/// The route of the open connection of a ``ConnectionModel``, for a reader on
/// each thread.
///
/// The model writes the box on the main actor: the route of a connection when
/// it opens, and `nil` when it closes. A GraphQL call reads the box on the
/// thread of the call, so it needs no turn of the main actor to find its
/// connection. A busy main thread, for example one that draws a window, then
/// does not delay a call that a background task started.
///
/// A route is one immutable value and a `Mutex` holds it, so a reader gets
/// the route of one connection as a whole: never the connection of one
/// connect with the subscriptions of another. A call that starts while the
/// model changes the route uses the route before or after the change.
final class SAHGraphQLRouteBox: Sendable {
    /// The route of the open connection, or `nil` when no connection is open.
    private let route = Mutex<SAHGraphQLRoute?>(nil)

    /// The route of the open connection, or `nil` when no connection is open.
    var current: SAHGraphQLRoute? {
        route.withLock { $0 }
    }

    /// Replaces the route.
    ///
    /// - Parameter route: The route of the connection that opened, or `nil`
    ///   for the close of the open connection.
    func set(_ route: SAHGraphQLRoute?) {
        self.route.withLock { $0 = route }
    }
}

extension ConnectionModel {
    /// The open connection and its GraphQL subscriptions.
    ///
    /// The call is not isolated to the main actor, and it does not suspend:
    /// it reads the ``SAHGraphQLRouteBox`` of the model. Thus each call of a
    /// ``SAHGraphQLClient`` finds its connection on the thread that it runs
    /// on.
    ///
    /// - Returns: The route of the open connection.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` when no connection is
    ///   open.
    nonisolated func graphQLRoute() throws -> SAHGraphQLRoute {
        guard let route = graphQLRouteBox.current else {
            throw SAHGraphQLError.connectionClosed
        }
        return route
    }
}

/// The backend of a ``SAHGraphQLClient`` over the ACP connection of a
/// ``ConnectionModel``: it sends the `_sah/graphql/*` messages.
///
/// Each call uses the connection that is open when the call starts. A
/// connection that closes during a call gives
/// ``SAHGraphQLError/connectionClosed``.
///
/// No call takes a turn of the main actor: each one reads its route with
/// ``ConnectionModel/graphQLRoute()``, on the thread of the call.
struct ConnectionGraphQLBackend: SAHGraphQLBackend {
    /// The model whose open connection carries each call.
    let model: ConnectionModel

    /// Returns when the time limit of the subscribe answer passed, and throws
    /// `CancellationError` when its task is cancelled first.
    let sleepForTheAnswerTimeLimit: @Sendable () async throws -> Void

    func execute(_ request: SAHGraphQLClient.Request) async throws -> JSONValue {
        let route = try model.graphQLRoute()
        let result = try await Self.mappingClose {
            try await route.connection.callExtensionMethod(
                SAH.GraphQL.Method.execute, request.executeParams, returning: SAH.GraphQL.ExecutionResult.self)
        }
        return result.jsonValue
    }

    /// Routes a new subscription, sends `_sah/graphql/subscribe`, and gives the
    /// stream when the agent answered.
    ///
    /// The call routes the subscription id before it sends the request,
    /// because the agent can send `_sah/graphql/next` before its answer. The
    /// stream keeps these results for the caller.
    ///
    /// The wait for the answer ends on the first of three events: the answer,
    /// the time limit of the answer, and the cancel of the caller. On the
    /// time limit and on the cancel the call throws at once, and
    /// ``RoutedSubscription/giveUp(_:)`` tells the agent. Nothing of the call
    /// stays behind while the agent still owes its answer.
    ///
    /// The agent gets exactly one `_sah/graphql/unsubscribe` for each
    /// subscription that it can hold and that did not end by itself: when the
    /// reader of the stream stops, and when the call throws for another
    /// reason than a refusal of the agent or the close of the connection.
    func subscribe(_ request: SAHGraphQLClient.Request) async throws -> AsyncThrowingStream<JSONValue, any Error> {
        let subscription = RoutedSubscription(route: try model.graphQLRoute())
        let (stream, continuation) = AsyncThrowingStream<JSONValue, any Error>.makeStream()
        guard subscription.route.subscriptions.open(subscription.id, continuation) else {
            throw SAHGraphQLError.connectionClosed
        }
        continuation.onTermination = { termination in
            guard case .cancelled = termination else {
                return
            }
            Task {
                await subscription.stop()
            }
        }
        let answer = Task {
            _ = try await Self.mappingClose {
                try await subscription.route.connection.callExtensionMethod(
                    SAH.GraphQL.Method.subscribe, request.subscribeParams(id: subscription.id),
                    returning: SAH.GraphQL.SubscribeResponse.self)
            }
        }
        do {
            try await Self.wait(for: answer, within: sleepForTheAnswerTimeLimit)
        } catch {
            subscription.giveUp(answer)
            throw error
        }
        return stream
    }

    func endpoints() async throws -> [SAHGraphQLClient.Endpoint] {
        let route = try model.graphQLRoute()
        let response = try await Self.mappingClose {
            try await route.connection.callExtensionMethod(
                SAH.GraphQL.Method.endpoints, SAH.GraphQL.EndpointsRequest(),
                returning: SAH.GraphQL.EndpointsResponse.self)
        }
        return response.endpoints.map(SAHGraphQLClient.Endpoint.init)
    }

    /// Waits for the answer of a subscribe request, for the time limit of the
    /// answer, or for the cancel of the caller: the first of the three.
    ///
    /// The three events go into one stream that keeps only its first element,
    /// so a later event changes nothing. The call cancels the sleep of the
    /// time limit when it ends. It does not cancel `answer`: the task that
    /// reads the result of `answer` ends with `answer`.
    ///
    /// - Parameters:
    ///   - answer: The task of the subscribe request.
    ///   - sleepForTheTimeLimit: Returns when the time limit passed, and
    ///     throws when its task is cancelled first.
    /// - Throws: The error of `answer`, ``SAHGraphQLError/subscribeTimedOut``
    ///   when the time limit passed first, or `CancellationError` when the
    ///   calling task is cancelled first.
    private static func wait(
        for answer: Task<Void, any Error>,
        within sleepForTheTimeLimit: @escaping @Sendable () async throws -> Void
    ) async throws {
        let (ends, end) = AsyncStream<Result<Void, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        Task {
            end.yield(await answer.result)
        }
        let timeLimit = Task {
            try await sleepForTheTimeLimit()
            end.yield(.failure(SAHGraphQLError.subscribeTimedOut))
        }
        defer {
            timeLimit.cancel()
        }
        // A cancel of its reader ends the stream with no element.
        for await first in ends {
            return try first.get()
        }
        // In `Task`, the bare name is its static method.
        throw _Concurrency.CancellationError()
    }

    /// Runs one call on the connection, and gives
    /// ``SAHGraphQLError/connectionClosed`` for a closed connection.
    ///
    /// - Parameter call: The call.
    /// - Returns: The result of the call.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` when the connection
    ///   closed, or each other error of the call.
    private static func mappingClose<Result>(_ call: () async throws -> Result) async throws -> Result {
        do {
            return try await call()
        } catch ConnectionError.closed {
            throw SAHGraphQLError.connectionClosed
        }
    }
}

/// One subscription of a ``ConnectionGraphQLBackend``, from its route to the
/// one `_sah/graphql/unsubscribe` that can end it.
///
/// The routing entry of the subscription is its owner token:
/// ``SAHGraphQLSubscriptions/remove(_:)`` gives the entry to one caller only.
/// The agent takes it with `_sah/graphql/complete` and `_sah/graphql/error`,
/// the close of the connection takes it, and ``stop()`` and ``giveUp(_:)``
/// take it. Only the last two send an unsubscribe, so the agent gets at most
/// one, and none for a subscription that it ended.
private struct RoutedSubscription: Sendable {
    /// The text that starts each diagnostic of a subscription.
    private static let logPrefix = "SAHGraphQLClient: "

    /// The new subscription id.
    let id = SAH.GraphQL.SubscriptionId(rawValue: UUID().uuidString)

    /// The connection that carries the subscription, with its routes.
    let route: SAHGraphQLRoute

    /// Stops a live subscription whose reader stopped the iteration or
    /// released the stream: sends `_sah/graphql/unsubscribe`, unless the
    /// subscription ended before.
    func stop() async {
        guard route.subscriptions.remove(id) != nil else {
            return
        }
        await sendUnsubscribe()
    }

    /// Gives up a subscription whose subscribe call throws, and tells the
    /// agent. The call returns at once.
    ///
    /// It cancels the request. When the agent still owes the answer, the
    /// connection then writes `$/cancel_request` after the request, the
    /// request ends at once, and the agent stops the opening. The agent keeps
    /// the cancel of a request whose handler did not register the
    /// subscription yet; it would lose an unsubscribe that comes so early.
    /// The cancel does nothing to a request that has ended.
    ///
    /// The cancel alone can lose a race: the agent can answer in the moment
    /// before it reads the cancel, and then it holds a live subscription that
    /// nobody reads. So a task sends `_sah/graphql/unsubscribe` as soon as
    /// the request ended, in each case where the agent can hold the
    /// subscription (``agentCanHoldTheSubscription(after:)``). The task waits
    /// only for the local end of the cancelled request, never for the agent.
    /// The agent ignores the unsubscribe of an id that it does not hold.
    ///
    /// - Parameter answer: The task of the subscribe request.
    func giveUp(_ answer: Task<Void, any Error>) {
        answer.cancel()
        guard route.subscriptions.remove(id) != nil else {
            return
        }
        Task {
            guard Self.agentCanHoldTheSubscription(after: await answer.result) else {
                return
            }
            await sendUnsubscribe()
        }
    }

    /// Tells whether the agent can hold the subscription of a subscribe
    /// request that ended with `answer`.
    ///
    /// The agent holds none after its refusal (a `RequestError`), and it
    /// stops each subscription itself when the connection closes. In each
    /// other case it can hold one: an answer, an answer that does not decode,
    /// and a request that the caller or a time limit ended before the answer.
    ///
    /// - Parameter answer: The end of the subscribe request.
    /// - Returns: `true` when an unsubscribe is due.
    private static func agentCanHoldTheSubscription(after answer: Result<Void, any Error>) -> Bool {
        guard case .failure(let error) = answer else {
            return true
        }
        switch error {
        case SAHGraphQLError.connectionClosed, is RequestError:
            return false
        default:
            return true
        }
    }

    /// Sends the `_sah/graphql/unsubscribe` of the subscription.
    private func sendUnsubscribe() async {
        do {
            try await route.connection.sendExtensionNotification(
                SAH.GraphQL.Method.unsubscribe, SAH.GraphQL.UnsubscribeNotification(subscriptionId: id))
        } catch {
            // The connection closed, so the agent stopped the subscription
            // itself. The log records the lost message.
            route.logger.log(
                Self.logPrefix + "the unsubscribe of a subscription did not reach the agent: \(type(of: error))")
        }
    }
}

extension SAHGraphQLClient.Request {
    /// The params of `_sah/graphql/execute` for this request.
    var executeParams: SAH.GraphQL.ExecuteRequest {
        SAH.GraphQL.ExecuteRequest(
            sessionId: sessionId, query: document, variables: .object(variables), operationName: operationName)
    }

    /// The params of `_sah/graphql/subscribe` for this request.
    ///
    /// - Parameter id: The new subscription id.
    /// - Returns: The params.
    func subscribeParams(id: SAH.GraphQL.SubscriptionId) -> SAH.GraphQL.SubscribeRequest {
        SAH.GraphQL.SubscribeRequest(
            subscriptionId: id, sessionId: sessionId, query: document, variables: .object(variables),
            operationName: operationName)
    }
}
