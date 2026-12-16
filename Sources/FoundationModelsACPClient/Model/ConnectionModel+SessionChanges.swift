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
// The group needs no session: the agent holds the endpoint of the group, and
// answers a call with no session id, also before the first session. So the
// model starts the follow after each load of a list. A follow that ended starts
// again at the next load of a list, and at the next session that the model
// opens.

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

    /// The text that starts each diagnostic of the follow.
    private static let followLogPrefix = "ConnectionModel: the follow of the session changes "

    /// Starts to follow the session changes of the agent, unless a follow
    /// runs already.
    ///
    /// The call does nothing when the model holds no list, or when the agent
    /// does not serve the session list and the session Trash. The follow runs
    /// in a task of its own. It ends when the agent does not serve the
    /// `sessions` group, when the agent ends the subscription, when a call of
    /// the follow fails, and when the connection closes. A later call starts
    /// it again: ``refreshSessions(cwd:)``, ``refreshTrashedSessions(cwd:)``,
    /// and each open of a session make one.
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
    ///   serve the `sessions` group, or when the call failed. A failure
    ///   is logged.
    private func subscribeToSessionChanges() async -> SessionChangeSignals? {
        let client = SAHGraphQLClient(connection: self)
        do {
            guard try await listsSessionsGroup(client) else { return nil }
            let cursor = try await newestChangeCursor(from: client)
            await makeListsCurrent()
            try Task.checkCancellation()
            return SessionChangeSignals(
                of: try await client.subscribe(
                    sessionId: nil,
                    document: Self.changesDocument,
                    variables: [Self.afterVariable: cursor]
                ))
        } catch {
            logEndOfTheFollow(because: error)
            return nil
        }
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
    /// - Returns: The cursor, as the variable of the subscription takes it.
    /// - Throws: ``SessionChangesError/noCursor`` when the answer has no
    ///   cursor, or the error of the agent or of the connection.
    private func newestChangeCursor(from client: SAHGraphQLClient) async throws -> JSONValue {
        let result = try await client.execute(sessionId: nil, document: Self.cursorDocument)
        guard case .object(let members) = result,
            case .object(let data)? = members["data"],
            let cursor = data[Self.sessionsGroupName]?.stringMember(Self.cursorMember)
        else {
            throw SessionChangesError.noCursor
        }
        return .string(cursor)
    }

    /// Logs why the follow of the session changes ended with an error.
    ///
    /// A closed connection, a cancel, and an agent with no GraphQL tunnel are
    /// not failures, so the call logs nothing for them.
    ///
    /// - Parameter error: The error that ended the follow.
    private func logEndOfTheFollow(because error: any Error) {
        switch error {
        case SAHGraphQLError.connectionClosed, is CancellationError:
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
