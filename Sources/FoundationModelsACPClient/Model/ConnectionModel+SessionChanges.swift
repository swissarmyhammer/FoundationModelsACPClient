import FoundationModelsACP

// The follow of the session changes of `ConnectionModel`: the session list and
// the Trash list follow the changes that this model did not make, for example
// a trash of another client of the agent, or a rename by the agent itself.
//
// ACP and the SAH extensions have no notification of their own for such a
// change. The agent tells it through the GraphQL tunnel, in the feed
// `sessionsChanged` of the group `sessions` of its one endpoint. A change names
// a session, and does not tell what the lists show now. Thus the model loads
// each list that it holds again, with `session/list`.
//
// The agent lists the group `sessions` with or without a live session, but it
// binds the data of the group to its live sessions. With no session id and no
// live session, a call gets the error `STORE_NOT_BOUND`. So the model tries to
// follow after each load of a list, and after each session that it opens.

extension ConnectionModel {
    /// The group of the composed schema that tells the session changes, as
    /// FoundationModelsMultitool names it (`SessionsGraph.endpointName`).
    private static let sessionsGroupName = "sessions"

    /// The query of the cursor of the newest change.
    private static let cursorDocument = "query { sessions { cursor } }"

    /// The name of the cursor in the group of the answer of
    /// ``cursorDocument``.
    private static let cursorMember = "cursor"

    /// The variable of ``changesDocument`` that takes the cursor.
    private static let afterVariable = "after"

    /// The subscription of the changes after a cursor. A feed is a root field
    /// of the composed schema, named for its group
    /// (`GraphQLCatalogGroup.feeds(ofGroup:extraFeeds:)` of
    /// FoundationModelsExtras).
    private static let changesDocument =
        "subscription($after: String) { sessionsChanged(after: $after) { added changed removed } }"

    /// The error code of a call to a group whose data the agent did not bind
    /// (`SchemaOnlyGraphQLEndpoint.StoreNotBound` of
    /// FoundationModelsExtras).
    private static let storeNotBoundCode = "STORE_NOT_BOUND"

    /// The text that starts each diagnostic of the follow.
    private static let followLogPrefix = "ConnectionModel: the follow of the session changes "

    /// Starts to follow the session changes of the agent, unless a follow
    /// runs already.
    ///
    /// The call does nothing when the model holds no list, or when the agent
    /// does not serve the session list and the session Trash. The follow runs
    /// in a task of its own. It ends when the agent does not serve the
    /// `sessions` group now, when the agent ends the subscription, and
    /// when the connection closes. A later call starts it again.
    func followSessionChanges() {
        guard sessionChangesFollow == nil, canListSessions, canTrashSessions,
            heldSessionList != nil || trashListQuery != nil
        else {
            return
        }
        sessionChangesFollow = Task { [weak self] in
            if let signals = await self?.subscribeToSessionChanges() {
                defer { signals.relay.cancel() }
                do {
                    for try await _ in signals.stream {
                        await self?.makeListsCurrent()
                    }
                } catch {
                    self?.logEndOfTheFollow(because: error)
                }
            }
            // A cancelled follow is no longer the follow of the model.
            if !Task.isCancelled {
                self?.sessionChangesFollow = nil
            }
        }
    }

    /// Records that the agent opened a session for this model, so it has a
    /// live session now, and starts to follow the session changes.
    func agentDidOpenSession() {
        openedSessionCount += 1
        followSessionChanges()
    }

    /// Stops the follow of the session changes.
    func stopFollowingSessionChanges() {
        sessionChangesFollow?.cancel()
        sessionChangesFollow = nil
    }

    /// Subscribes to the session changes of the agent, with no gap to the
    /// lists of the model.
    ///
    /// The call reads the cursor of the newest change, then loads the lists
    /// again, and then subscribes to the changes after that cursor. Thus the
    /// lists show each change before the cursor, and the subscription gives
    /// each change after it.
    ///
    /// - Returns: The signals of the changes, or `nil` when the agent does not
    ///   serve the `sessions` group now, or when the call failed. A failure
    ///   is logged.
    private func subscribeToSessionChanges() async -> SessionChangeSignals? {
        let client = SAHGraphQLClient(connection: self)
        do {
            guard let cursor = try await servedChangeCursor(from: client) else { return nil }
            await makeListsCurrent()
            try Task.checkCancellation()
            return SessionChangeSignals(
                of: client.subscribe(
                    sessionId: nil,
                    document: Self.changesDocument,
                    variables: [Self.afterVariable: cursor]
                ))
        } catch {
            logEndOfTheFollow(because: error)
            return nil
        }
    }

    /// Reads the cursor of the newest change, when the agent serves the
    /// `sessions` group now.
    ///
    /// When the agent opens a session while the call waits for an answer, the
    /// answer can be older than the session. The call then asks again.
    ///
    /// - Parameter client: The client of the GraphQL tunnel.
    /// - Returns: The cursor, as the variable of the subscription takes it, or
    ///   `nil` when the agent does not serve the group now.
    /// - Throws: ``SessionChangesError/noCursor`` when the answer has no
    ///   cursor, or the error of the agent or of the connection.
    private func servedChangeCursor(from client: SAHGraphQLClient) async throws -> JSONValue? {
        var countAtRequest: Int
        repeat {
            countAtRequest = openedSessionCount
            if try await listsSessionsGroup(client), let cursor = try await newestChangeCursor(from: client) {
                return cursor
            }
        } while countAtRequest != openedSessionCount
        return nil
    }

    /// Tells whether the endpoint list of the agent has the `sessions` group.
    ///
    /// - Parameter client: The client of the GraphQL tunnel.
    /// - Returns: `true` when the one endpoint of the agent has the group.
    /// - Throws: The error of the agent or of the connection.
    private func listsSessionsGroup(_ client: SAHGraphQLClient) async throws -> Bool {
        try await client.endpoints().contains { endpoint in
            endpoint.name == SAH.GraphQL.oneEndpointName
                && endpoint.groups.contains { $0.name == Self.sessionsGroupName }
        }
    }

    /// Reads the cursor of the newest change of the sessions.
    ///
    /// - Parameter client: The client of the GraphQL tunnel.
    /// - Returns: The cursor, or `nil` when the agent did not bind the data of
    ///   the group, because it has no live session.
    /// - Throws: ``SessionChangesError/noCursor`` when the answer has no
    ///   cursor, or the error of the agent or of the connection.
    private func newestChangeCursor(from client: SAHGraphQLClient) async throws -> JSONValue? {
        let result = try await client.execute(sessionId: nil, document: Self.cursorDocument)
        guard case .object(let members) = result else {
            throw SessionChangesError.noCursor
        }
        if case .array(let errors)? = members["errors"], errors.contains(where: Self.isStoreNotBound) {
            return nil
        }
        guard case .object(let data)? = members["data"],
            let cursor = data[Self.sessionsGroupName]?.stringMember(Self.cursorMember)
        else {
            throw SessionChangesError.noCursor
        }
        return .string(cursor)
    }

    /// Tells whether a GraphQL error has the code ``storeNotBoundCode``.
    ///
    /// - Parameter error: One element of the `errors` of a result.
    /// - Returns: `true` when its `extensions.code` is that code.
    private static func isStoreNotBound(_ error: JSONValue) -> Bool {
        guard case .object(let members) = error else { return false }
        return members["extensions"]?.stringMember("code") == storeNotBoundCode
    }

    /// Logs why the follow of the session changes ended with an error.
    ///
    /// A closed connection, a cancel, an agent with no GraphQL tunnel, and a
    /// subscription that the agent refused with `STORE_NOT_BOUND` (it has no
    /// live session now) are not failures, so the call logs nothing for them.
    ///
    /// - Parameter error: The error that ended the follow.
    private func logEndOfTheFollow(because error: any Error) {
        switch error {
        case SAHGraphQLError.connectionClosed, is CancellationError:
            return
        case SAHGraphQLError.graphQL(.array(let errors)) where errors.contains(where: Self.isStoreNotBound):
            return
        case let refusal as RequestError where refusal.code == .methodNotFound:
            return
        default:
            connectionLogger.log(Self.followLogPrefix + "ended: \(error)")
        }
    }
}

/// Why the follow of the session changes cannot subscribe.
enum SessionChangesError: Error {
    /// The answer of the cursor query has no cursor.
    case noCursor
}
