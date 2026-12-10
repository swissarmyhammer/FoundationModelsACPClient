import FoundationModelsACP

import FoundationModelsACPClient

/// The endpoint list of the GraphQL tests: the one endpoint `sah` of a host,
/// with its groups, in the form of the wire and in the form of the client.
enum SAHEndpointFixtures {
    /// A group with the session folder as its scope.
    static let kanbanGroup = SAH.GraphQL.Group(
        name: "kanban", scope: .sessionFolder, owner: "FoundationModelsKanban", version: "1")

    /// A group with the server as its scope.
    static let settingsGroup = SAH.GraphQL.Group(
        name: "settings", scope: .server, owner: "FoundationModelsSettings", version: "2")

    /// A group with a scope that this library does not know.
    static let futureGroup = SAH.GraphQL.Group(
        name: "future", scope: SAH.GraphQL.Scope(rawValue: "galaxy"), owner: "FoundationModelsFuture", version: "1")

    /// The one endpoint `sah` of the wire, with ``kanbanGroup`` and
    /// ``settingsGroup``.
    static let wireEndpoint = SAH.GraphQL.Endpoint(
        name: SAH.GraphQL.oneEndpointName, version: "kanban:1,settings:2",
        schema: "type Query { kanban: Int settings: Int }", groups: [kanbanGroup, settingsGroup])

    /// The client form of ``wireEndpoint``.
    static let clientEndpoint = SAHGraphQLClient.Endpoint(
        name: SAH.GraphQL.oneEndpointName, version: "kanban:1,settings:2",
        schema: "type Query { kanban: Int settings: Int }", groups: [kanbanGroup, settingsGroup])
}
