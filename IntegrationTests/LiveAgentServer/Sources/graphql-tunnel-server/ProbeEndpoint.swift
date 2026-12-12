import Foundation
import FoundationModels
import FoundationModelsACPAgent
import FoundationModelsExtras
import GraphQL
import Synchronization

/// The variables that the probe endpoint reads from a subscription.
private struct ProbeSubscription: Decodable {
    /// The count of events that the stream gives, numbered from 1.
    var events: Int?

    /// Whether the stream stays open after its events.
    var holds: Bool?

    /// Whether the stream watches the cancellations of the other streams,
    /// in place of its own events.
    var watchesCancellations: Bool?
}

/// The streams that watch the cancellation of each other subscription
/// stream of the probe endpoint.
private final class CancellationWatchers: Sendable {
    /// The continuation of each watching stream.
    private let watchers = Mutex<[UUID: AsyncThrowingStream<String, Error>.Continuation]>([:])

    /// Adds one watching stream. Its first event tells that it watches.
    ///
    /// - Returns: The stream.
    func watch() -> AsyncThrowingStream<String, Error> {
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let key = UUID()
        watchers.withLock { $0[key] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.watchers.withLock { _ = $0.removeValue(forKey: key) }
        }
        continuation.yield(ProbeEndpoint.watchingEventText)
        return stream
    }

    /// Gives one event to each watching stream: a stream was cancelled.
    func streamWasCancelled() {
        for continuation in watchers.withLock({ Array($0.values) }) {
            continuation.yield(ProbeEndpoint.cancelledEventText)
        }
    }
}

/// The small GraphQL endpoint of the integration test of the GraphQL tunnel.
///
/// It runs no GraphQL engine, because the test checks the tunnel and the
/// client, and not a schema. The agent checks each document of the client
/// against its composed schema, and gives this endpoint the document of the
/// group `probe` only. A feed of the composed schema gives its root field the
/// name of the composed field, so each event has the key ``feedName``:
///
/// - `execute` gives `{"data":{"echo":<text>}}`, where the text is the JSON
///   text of the whole variables map that the endpoint got, with sorted keys.
/// - `subscribe` gives the events with the numbers 1, 2 and so on, as many as
///   the `events` variable tells. The stream then ends, unless the `holds`
///   variable is `true`.
/// - `subscribe` with the `watchesCancellations` variable `true` gives the
///   event with the number 0 at once, and then the event with the number -1
///   each time the server cancels another stream of this endpoint, for
///   example at `_sah/graphql/unsubscribe`.
struct ProbeEndpoint: GraphQLEndpoint {
    /// The name of the endpoint, and of its group in the composed schema.
    static let groupName = "probe"

    /// The root field of `Query` that gives the variables back, as JSON text.
    static let echoFieldName = "echo"

    /// The root field of `Subscription` of this endpoint.
    static let eventFieldName = "event"

    /// The root field of `Subscription` of the composed schema: the group name
    /// and the name of ``eventFieldName``.
    static let feedName = "probeEvent"

    /// The JSON text of the first event of a watching stream.
    static let watchingEventText = eventText(number: 0)

    /// The JSON text of the event of a cancelled stream.
    static let cancelledEventText = eventText(number: -1)

    /// Gives the JSON text of one event.
    ///
    /// - Parameter number: The number that the event holds.
    /// - Returns: The response of the event.
    static func eventText(number: Int) -> String {
        #"{"data":{"\#(feedName)":\#(number)}}"#
    }

    /// The name of the endpoint: the name of its group.
    let name = ProbeEndpoint.groupName

    /// The version of the schema.
    let version = "1"

    /// The session of a call selects the folder, so the call needs a session.
    let scope = GraphQLEndpointScope.sessionFolder

    /// The SDL of the schema.
    let schema = """
        type Query { \(ProbeEndpoint.echoFieldName)(word: String): String }
        type Subscription {
          \(ProbeEndpoint.eventFieldName)(events: Int, holds: Boolean, watchesCancellations: Boolean): Int
        }
        """

    /// No name hints: the endpoint runs no GraphQL engine, so it has no
    /// wrong name to correct.
    let nameHints: [String: String] = [:]

    /// The streams that watch the cancellations.
    private let watchers = CancellationWatchers()

    func execute(
        query _: String, variables: [String: Map], operationName _: String?, viewer _: GraphQLViewer?
    ) async throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let variablesText = try String(decoding: encoder.encode(variables), as: UTF8.self)
        // The type of the field is `String`, so the JSON text of the map goes
        // into the response as one JSON string.
        let echo = try String(decoding: encoder.encode(variablesText), as: UTF8.self)
        return #"{"data":{"\#(Self.echoFieldName)":\#(echo)}}"#
    }

    func subscribe(
        query _: String, variables: [String: Map], operationName _: String?, viewer _: GraphQLViewer?
    ) async throws -> AsyncThrowingStream<String, Error> {
        let options = try JSONDecoder().decode(ProbeSubscription.self, from: JSONEncoder().encode(variables))
        if options.watchesCancellations == true {
            return watchers.watch()
        }
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let watchers = watchers
        continuation.onTermination = { termination in
            if case .cancelled = termination {
                watchers.streamWasCancelled()
            }
        }
        for index in 0..<max(options.events ?? 0, 0) {
            continuation.yield(Self.eventText(number: index + 1))
        }
        if options.holds != true {
            continuation.finish()
        }
        return stream
    }
}

/// The tool that gives the probe endpoint and its group of the composed
/// schema to each session.
struct ProbeTool: GraphQLEndpointTool, OperationDescribing, GraphQLCatalogGroupProviding {
    /// The wire arguments; the tool reads nothing from them.
    @Generable
    struct Arguments {}

    let name = ProbeEndpoint.groupName

    let description = "a session tool that gives the GraphQL probe endpoint of the integration test"

    /// The probe tool has no operation.
    let operationDescriptors: [OperationDescriptor] = []

    /// The probe endpoint. Each session shares it, so a stream of one session
    /// sees the cancellation of each other stream.
    private let endpoint = ProbeEndpoint()

    var graphQLEndpoints: [any GraphQLEndpoint] { [endpoint] }

    var graphQLGroups: [GraphQLCatalogGroup] {
        [group(over: endpoint)]
    }

    /// The factory that mounts this tool in each session. Its schema-only
    /// group puts the probe fields into the schema of `sah`, which the agent
    /// composes before a session exists.
    var sessionToolFactory: SessionToolFactory {
        let schemaOnly = SchemaOnlyGraphQLEndpoint(
            name: endpoint.name, version: endpoint.version, scope: endpoint.scope,
            schema: endpoint.schema, executableSchema: nil, fieldMarks: endpoint.fieldMarks,
            nameHints: endpoint.nameHints)
        return SessionToolFactory(schemaOnlyGroup: group(over: schemaOnly)) { _ in
            [SessionOperationMount(noun: name, tool: self)]
        }
    }

    /// Makes the group of the probe endpoint. The live group and the
    /// schema-only group come from here.
    ///
    /// - Parameter groupEndpoint: The endpoint of the group.
    /// - Returns: The group.
    private func group(over groupEndpoint: any GraphQLEndpoint) -> GraphQLCatalogGroup {
        GraphQLCatalogGroup(
            name: groupEndpoint.name, scope: groupEndpoint.scope, hasChanges: false, sdl: groupEndpoint.schema,
            standardFields: GraphQLCatalogGroup.Fields(),
            extraFields: GraphQLCatalogGroup.Fields(
                query: [ProbeEndpoint.echoFieldName: ProbeEndpoint.echoFieldName]),
            feeds: [ProbeEndpoint.feedName: ProbeEndpoint.eventFieldName],
            fieldMarks: groupEndpoint.fieldMarks, endpoint: { _ in groupEndpoint })
    }

    /// The model never calls the probe tool.
    func call(arguments _: Arguments) async throws -> String {
        ""
    }

    /// The tool has no operation, so no caller runs one.
    func perform(_: GeneratedContent) async throws -> String {
        ""
    }
}
