import FoundationModelsACP

/// The client side of the SAH GraphQL tunnel (ACPC-6).
///
/// The client models of an app read the server state through this type. It
/// sends a GraphQL document string, its variables and its operation name to
/// the one endpoint of the server, `sah` (``SAH/GraphQL/oneEndpointName``),
/// and it gives the JSON result. A request names no endpoint: each root field
/// of the composed schema of `sah` is a group, and the server checks the
/// scope of each group. The client does not parse GraphQL, and it does not
/// link a GraphQL engine (D79).
///
/// Make it over the ACP connection of a ``ConnectionModel``
/// (``init(connection:subscribeAnswerTimeLimit:clock:)``), which sends the `_sah/graphql/*` messages to the
/// agent. Make it with a stub handler (``init(stub:)``) for the Step 0 stubs
/// of an app, for previews and for tests: the stub handler answers with
/// sample JSON. The calls of this type are the same for the two
/// initializers, so the client models and the views do not change when the
/// stub handler changes to the ACP connection.
///
/// The endpoint list comes from two places:
///
/// - ``ConnectionModel/sah`` and ``ConnectionModel/graphQLEndpoints`` hold
///   the list that the agent sent in `_meta.sah` of the `initialize` answer.
///   A UI can observe them. They do not change until the next `initialize`.
/// - ``endpoints()`` gives the live list of the agent. It always sends
///   `_sah/graphql/endpoints`, so the groups and the version of `sah` are the
///   ones of now.
public final class SAHGraphQLClient: Sendable {
    /// One GraphQL operation for the one endpoint of the server.
    public struct Request: Hashable, Sendable {
        /// The session that selects the data of the call, or `nil` for no
        /// session. For a group with the session folder as its scope, the
        /// folder of this session selects the data, and the server refuses a
        /// call with no session. A group with the server as its scope accepts
        /// a call with no session. The client sends the value that the caller
        /// gives, and does not check it.
        public var sessionId: SessionId?

        /// The GraphQL document.
        public var document: String

        /// The variables of the operation.
        public var variables: [String: JSONValue]

        /// The operation in the document to run, or `nil` when the document
        /// has only one operation.
        public var operationName: String?

        /// Makes a request.
        ///
        /// - Parameters:
        ///   - sessionId: The session that selects the data of the call, or
        ///     `nil` for no session.
        ///   - document: The GraphQL document.
        ///   - variables: The variables of the operation.
        ///   - operationName: The operation in the document to run.
        public init(
            sessionId: SessionId?,
            document: String,
            variables: [String: JSONValue] = [:],
            operationName: String? = nil
        ) {
            self.sessionId = sessionId
            self.document = document
            self.variables = variables
            self.operationName = operationName
        }
    }

    /// One endpoint that the server gives: the server lists one, `sah`
    /// (``SAH/GraphQL/oneEndpointName``).
    public struct Endpoint: Hashable, Sendable {
        /// The name of the endpoint: `sah`.
        public var name: String

        /// The version of the composed schema of the endpoint, for example
        /// `agents:3,kanban:2`. The value is opaque text; see
        /// `SAH.GraphQL.Endpoint.version`.
        public var version: String

        /// The composed schema of the endpoint, in SDL.
        public var schema: String

        /// The groups of the composed schema: one for each root field, each
        /// with its scope, in the order of the server.
        ///
        /// The scope of a group is open text on the wire. The client does
        /// not check it: the server checks the scope of each group of a call.
        public var groups: [SAH.GraphQL.Group]

        /// Makes an endpoint.
        ///
        /// - Parameters:
        ///   - name: The name of the endpoint.
        ///   - version: The version of the composed schema.
        ///   - schema: The composed schema, in SDL.
        ///   - groups: The groups of the composed schema.
        public init(name: String, version: String, schema: String, groups: [SAH.GraphQL.Group]) {
            self.name = name
            self.version = version
            self.schema = schema
            self.groups = groups
        }

        /// Makes the endpoint of the client for one endpoint of the wire.
        ///
        /// The answer of `_sah/graphql/endpoints` and `_meta.sah` of the
        /// `initialize` answer both use this conversion.
        ///
        /// - Parameter endpoint: The endpoint of the wire.
        init(_ endpoint: SAH.GraphQL.Endpoint) {
            self.init(name: endpoint.name, version: endpoint.version, schema: endpoint.schema, groups: endpoint.groups)
        }
    }

    /// The place that answers each call: a stub handler or an ACP
    /// connection.
    private let backend: any SAHGraphQLBackend

    /// The longest time that ``subscribe(sessionId:document:variables:operationName:)``
    /// waits for the answer of the agent, unless
    /// ``init(connection:subscribeAnswerTimeLimit:clock:)`` gets another
    /// limit: 10 seconds.
    ///
    /// The agent answers `_sah/graphql/subscribe` when it registered the
    /// subscriber, with no model work and no read of the data. That takes
    /// milliseconds. An agent that needs 10 seconds for it is stuck, and a
    /// person does not wait longer than that for a list to show its rows.
    public static let defaultSubscribeAnswerTimeLimit: Duration = .seconds(10)

    /// Makes a client that sends each call over the ACP connection of a
    /// connection model.
    ///
    /// Each call uses the connection that is open when the call starts, so
    /// the client keeps working after the host connects the model again. The
    /// model serves the `_sah/graphql/next`, `_sah/graphql/complete` and
    /// `_sah/graphql/error` notifications of the agent for each subscription
    /// of the client. A call with no open connection throws
    /// ``SAHGraphQLError/connectionClosed``.
    ///
    /// No call takes a turn of the main actor. A call from a background task
    /// gives its result as soon as the agent answers, also while the main
    /// thread is busy, for example with the update of a window.
    ///
    /// The time limit of the subscribe answer is a limit of this client. The
    /// `RequestTimeLimit` of the connection does not change it, so a
    /// connection with no request limit still gives a `subscribe` that ends.
    ///
    /// - Parameters:
    ///   - connection: The connection model whose connection carries each
    ///     call.
    ///   - subscribeAnswerTimeLimit: The longest time that a `subscribe` waits
    ///     for the answer of the agent. After it, the call throws
    ///     ``SAHGraphQLError/subscribeTimedOut``.
    ///   - clock: The clock of that time limit. Tests give a manual clock, so
    ///     no test reads the wall clock.
    public init(
        connection: ConnectionModel,
        subscribeAnswerTimeLimit: Duration = SAHGraphQLClient.defaultSubscribeAnswerTimeLimit,
        clock: some Clock<Duration> = ContinuousClock()
    ) {
        backend = ConnectionGraphQLBackend(
            model: connection,
            sleepForTheAnswerTimeLimit: { try await clock.sleep(for: subscribeAnswerTimeLimit) })
    }

    /// Makes a client that sends each call to a stub handler, and not to an
    /// ACP connection.
    ///
    /// - Parameter stub: The handler that answers each call with sample
    ///   JSON.
    public init(stub: some SAHGraphQLStubHandler) {
        backend = StubGraphQLBackend(stub: stub)
    }

    /// Runs a query or a mutation (`_sah/graphql/execute`).
    ///
    /// The operation runs on the one endpoint of the server.
    ///
    /// - Parameters:
    ///   - sessionId: The session that selects the data of the call, or `nil`
    ///     for no session. See ``Request/sessionId``.
    ///   - document: The GraphQL document.
    ///   - variables: The variables of the operation.
    ///   - operationName: The operation in the document to run.
    /// - Returns: The GraphQL result, with its `data` and `errors` members as
    ///   the server sends them. A GraphQL error in `errors` does not throw.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` when no connection is
    ///   open or the connection closes before the result, a `RequestError`
    ///   when the agent refuses the request, or an error of the stub handler.
    public func execute(
        sessionId: SessionId?,
        document: String,
        variables: [String: JSONValue] = [:],
        operationName: String? = nil
    ) async throws -> JSONValue {
        try await backend.execute(
            Request(
                sessionId: sessionId,
                document: document,
                variables: variables,
                operationName: operationName
            )
        )
    }

    /// Starts a subscription (`_sah/graphql/subscribe`) on the one endpoint
    /// of the server, and waits until it is live.
    ///
    /// The call returns when the agent answered the request. That answer tells
    /// that the subscription is live (`SAH.GraphQL.SubscribeResponse`). Thus a
    /// client that must lose no change calls `subscribe` first, and then reads
    /// the state: each change after that read is in the stream. A result that the agent sends before its answer
    /// is in the stream too.
    ///
    /// A subscription that does not start throws at the call, and gives no
    /// stream: a call with no open connection, a connection that closes
    /// before the answer, a request that the agent refuses, and an answer
    /// that does not come within the time limit of the client
    /// (``defaultSubscribeAnswerTimeLimit``). That limit is independent of
    /// the request time limit of the connection, so the wait always ends. A
    /// cancel of the calling task ends the wait at once.
    ///
    /// When the call throws on the time limit, on a cancel, or on an answer
    /// that is no answer, the client tells the agent at once: it cancels the
    /// request, and it sends `_sah/graphql/unsubscribe`. So the agent keeps
    /// no subscription that nobody reads.
    ///
    /// Each element is one GraphQL result of `_sah/graphql/next`, in the
    /// order that the server sends them. The client gives each new
    /// subscription its own subscription id, and reads only the
    /// notifications of that id.
    ///
    /// The rule for the end of the stream:
    ///
    /// - `_sah/graphql/complete` finishes the stream normally. The iteration
    ///   ends, and nothing throws.
    /// - `_sah/graphql/error` throws ``SAHGraphQLError/graphQL(_:)`` with the
    ///   `errors` array that the server sent.
    /// - A closed connection throws ``SAHGraphQLError/connectionClosed``.
    /// - The client does not subscribe again by itself, after each of these
    ///   ends. The client model decides when to resume, and from which
    ///   cursor.
    /// - When the caller stops the iteration of the stream (its task is
    ///   cancelled, or the stream is released), the client sends
    ///   `_sah/graphql/unsubscribe` for the subscription id. After the end of
    ///   the stream, the client sends no unsubscribe.
    ///
    /// - Parameters:
    ///   - sessionId: The session that selects the data of the call, or `nil`
    ///     for no session. See ``Request/sessionId``.
    ///   - document: The GraphQL document.
    ///   - variables: The variables of the operation.
    ///   - operationName: The operation in the document to run.
    /// - Returns: The stream of the GraphQL results of the live subscription.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` when no connection is
    ///   open or the connection closes before the answer,
    ///   ``SAHGraphQLError/subscribeTimedOut`` when the agent does not answer
    ///   within the time limit, a `RequestError` when the agent refuses the
    ///   request, `CancellationError` when the calling task is cancelled
    ///   before the answer, or an error of the stub handler.
    public func subscribe(
        sessionId: SessionId?,
        document: String,
        variables: [String: JSONValue] = [:],
        operationName: String? = nil
    ) async throws -> AsyncThrowingStream<JSONValue, any Error> {
        try await backend.subscribe(
            Request(
                sessionId: sessionId,
                document: document,
                variables: variables,
                operationName: operationName
            )
        )
    }

    /// Lists the endpoints of the server (`_sah/graphql/endpoints`).
    ///
    /// The list is the live list of the agent: the one endpoint `sah`, with
    /// its version and its groups of now. Over an ACP connection, the call
    /// always sends `_sah/graphql/endpoints`, also when
    /// ``ConnectionModel/sah`` is set. ``ConnectionModel/graphQLEndpoints``
    /// holds the list of the `initialize` answer.
    ///
    /// - Returns: The endpoints.
    /// - Throws: ``SAHGraphQLError/connectionClosed`` when no connection is
    ///   open or the connection closes before the list, a `RequestError` when
    ///   the agent refuses the request, or an error of the stub handler.
    public func endpoints() async throws -> [Endpoint] {
        try await backend.endpoints()
    }
}
