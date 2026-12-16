import Foundation
import FoundationModelsACP
import FoundationModelsExtras
import GraphQL

/// Why ``SAHGraphQLClient/endpoint(sessionId:)`` cannot give an endpoint.
public enum SAHGraphQLEndpointError: Error, Hashable, Sendable {
    /// The server lists no endpoint with this name. The name is the one
    /// endpoint of the host, ``SAH/GraphQL/oneEndpointName`` (`sah`).
    case unknownEndpoint(name: String)
}

/// The one endpoint of the server, `sah`, as a `GraphQLEndpoint` of
/// FoundationModelsExtras.
///
/// Each call goes through the `_sah/graphql/*` tunnel of a
/// ``SAHGraphQLClient``. A host gives this value to a view model that knows
/// only `GraphQLEndpoint`. The same view model can take an endpoint of the
/// process, for example `KanbanGraph`, in its tests.
///
/// Get a value from ``SAHGraphQLClient/endpoint(sessionId:)``. The value
/// runs no GraphQL engine. It uses only the `Map` value type of the GraphQL
/// package, which the protocol names.
///
/// - The name, the version, the composed schema and the groups come from
///   `_sah/graphql/endpoints`.
/// - Each call sends the session id of the value, or no session id. Each
///   root field of the schema is a group with its own scope, and the server
///   checks it: a call to a group with the session folder as its scope and no
///   session id gets a GraphQL error.
/// - The client does not send the `viewer` of a call.
/// - Each result is JSON text with sorted keys and no escaped slashes.
public struct SAHGraphQLEndpoint: GraphQLEndpoint {
    /// The name of the endpoint: `sah`.
    public let name: String

    /// The version of the composed schema of the endpoint.
    public let version: String

    /// The scope of the endpoint: `server`, as the composed endpoint of the
    /// host states it. Each group has its own scope (``groups``), and the
    /// server checks it for each call.
    public var scope: GraphQLEndpointScope { .server }

    /// The composed schema of the endpoint, in SDL.
    public let schema: String

    /// The groups of the composed schema: one for each root field, each with
    /// its scope.
    public let groups: [SAH.GraphQL.Group]

    /// No name hints: `[:]`.
    ///
    /// The gate of the agent corrects a wrong name in each call that goes
    /// through the `_sah/graphql/*` tunnel, with the hints of the endpoint of
    /// the server. `_sah/graphql/endpoints` does not send these hints. A door
    /// in front of this value would give a second correction, so this value
    /// states none.
    public var nameHints: [String: String] { [:] }

    /// The session that each call sends, or `nil` for calls with no session.
    public let sessionId: SessionId?

    /// The client that sends each call.
    private let client: SAHGraphQLClient

    /// Runs the cancel of the task of a subscription after the end of its
    /// stream.
    private let afterCancel: AfterCancelScheduler

    /// Makes an endpoint over a client.
    ///
    /// - Parameters:
    ///   - endpoint: The endpoint of the server.
    ///   - sessionId: The session of each call, or `nil` for calls with no
    ///     session.
    ///   - client: The client that sends each call.
    ///   - afterCancel: Runs the cancel of the task of a subscription after
    ///     the end of its stream. A test holds the cancel to show that the
    ///     cancel of the reader does not do it.
    init(
        _ endpoint: SAHGraphQLClient.Endpoint,
        sessionId: SessionId?,
        client: SAHGraphQLClient,
        afterCancel: @escaping AfterCancelScheduler = runAfterCancel
    ) {
        self.afterCancel = afterCancel
        name = endpoint.name
        version = endpoint.version
        schema = endpoint.schema
        groups = endpoint.groups
        self.sessionId = sessionId
        self.client = client
    }

    /// Runs one GraphQL document through `_sah/graphql/execute`.
    ///
    /// - Parameters:
    ///   - query: The GraphQL document.
    ///   - variables: The values of the variables of the document.
    ///   - operationName: The operation of the document to run, or `nil`.
    ///   - viewer: Not used. The client sends no viewer.
    /// - Returns: The GraphQL response as JSON text. A GraphQL error does not
    ///   throw: the response holds it in `errors`.
    /// - Throws: The errors of ``SAHGraphQLClient/execute(sessionId:document:variables:operationName:)``,
    ///   or an error of the JSON coders.
    public func execute(
        query: String,
        variables: [String: Map],
        operationName: String?,
        viewer: GraphQLViewer?
    ) async throws -> String {
        let result = try await client.execute(
            sessionId: sessionId,
            document: query,
            variables: try Self.jsonVariables(variables),
            operationName: operationName
        )
        return try Self.text(of: result)
    }

    /// Starts one GraphQL subscription through `_sah/graphql/subscribe`, and
    /// waits until it is live, as
    /// ``SAHGraphQLClient/subscribe(sessionId:document:variables:operationName:)``
    /// does. Each change after the return is in the stream.
    ///
    /// The stream follows the rule of `GraphQLEndpoint`: a
    /// `_sah/graphql/error` gives one last response with the `errors` of the
    /// server, and the stream then ends normally. A connection that closes
    /// ends the stream with ``SAHGraphQLError/connectionClosed``.
    /// When the caller stops the iteration, the client sends
    /// `_sah/graphql/unsubscribe`.
    ///
    /// - Parameters:
    ///   - query: The subscription document.
    ///   - variables: The values of the variables of the document.
    ///   - operationName: The operation of the document to run, or `nil`.
    ///   - viewer: Not used. The client sends no viewer.
    /// - Returns: The GraphQL response of each event as JSON text.
    /// - Throws: The errors of
    ///   ``SAHGraphQLClient/subscribe(sessionId:document:variables:operationName:)``,
    ///   or an error of the JSON coders for the variables.
    public func subscribe(
        query: String,
        variables: [String: Map],
        operationName: String?,
        viewer: GraphQLViewer?
    ) async throws -> AsyncThrowingStream<String, Error> {
        let results = try await client.subscribe(
            sessionId: sessionId,
            document: query,
            variables: try Self.jsonVariables(variables),
            operationName: operationName
        )
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let forward = Task {
            do {
                for try await result in results {
                    continuation.yield(try Self.text(of: result))
                }
                continuation.finish()
            } catch SAHGraphQLError.graphQL(let errors) {
                continuation.yield(Self.errorsText(errors))
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let afterCancel = afterCancel
        continuation.onTermination = { _ in
            // The cancel of another task: see ``AfterCancelScheduler``.
            afterCancel { forward.cancel() }
        }
        return stream
    }

    /// Gives the variables of a call as the JSON values of the tunnel.
    ///
    /// - Parameter variables: The `Map` values of the variables.
    /// - Returns: The JSON values.
    /// - Throws: An error of the JSON coders.
    private static func jsonVariables(_ variables: [String: Map]) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(variables))
    }

    /// Gives a GraphQL result as JSON text with sorted keys and no escaped
    /// slashes, the form of the endpoints of FoundationModelsExtras.
    ///
    /// - Parameter result: The result.
    /// - Returns: The JSON text.
    /// - Throws: An error of the JSON encoder.
    private static func text(of result: JSONValue) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(result), as: UTF8.self)
    }

    /// Gives the response of a subscription that the server ended with
    /// errors.
    ///
    /// - Parameter errors: The `errors` array of `_sah/graphql/error`.
    /// - Returns: The `{"errors": ...}` JSON text.
    private static func errorsText(_ errors: JSONValue) -> String {
        // A JSONValue always encodes, so the fallback is not reachable.
        (try? text(of: .object(["errors": errors]))) ?? #"{"errors":[]}"#
    }
}

extension SAHGraphQLClient {
    /// Gives the one endpoint of the server, `sah`
    /// (``SAH/GraphQL/oneEndpointName``), as a `GraphQLEndpoint` of
    /// FoundationModelsExtras.
    ///
    /// The call reads `_sah/graphql/endpoints` one time, for the version, the
    /// composed schema and the groups of the endpoint. Each call of the
    /// endpoint then goes through this client.
    ///
    /// - Parameter sessionId: The session that each call of the endpoint
    ///   sends, or `nil` for calls with no session. It selects the data of
    ///   each group with the session folder as its scope; the server refuses
    ///   a call to such a group with no session.
    /// - Returns: The endpoint.
    /// - Throws: ``SAHGraphQLEndpointError/unknownEndpoint(name:)`` when the
    ///   server lists no endpoint `sah`, or an error of ``endpoints()``.
    public func endpoint(sessionId: SessionId?) async throws -> SAHGraphQLEndpoint {
        let name = SAH.GraphQL.oneEndpointName
        guard let endpoint = try await endpoints().first(where: { $0.name == name }) else {
            throw SAHGraphQLEndpointError.unknownEndpoint(name: name)
        }
        return SAHGraphQLEndpoint(endpoint, sessionId: sessionId, client: self)
    }
}
