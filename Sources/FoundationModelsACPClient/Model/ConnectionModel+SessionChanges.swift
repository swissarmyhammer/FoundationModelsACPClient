import FoundationModelsACP

// The follow of the session changes of `ConnectionModel`: the session list and
// the Trash list follow the changes that this model did not make, for example
// a trash of another client of the agent, or a rename by the agent itself.
//
// ACP and the SAH extensions have no notification of their own for such a
// change. The agent tells it through the GraphQL tunnel, in the subscription
// `changes` of its `sessions` endpoint. A change names a session, and does not
// tell what the lists show now. Thus the model loads each list that it holds
// again, with `session/list`.
//
// The `sessions` endpoint is an endpoint of a session of the agent. The agent
// serves it with no session id only while it has a live session. So the model
// tries to follow after each load of a list, and after each session that it
// opens.

extension ConnectionModel {
    /// The name of the GraphQL endpoint that tells the session changes.
    private static let sessionsEndpointName = "sessions"

    /// The query of the cursor of the newest change.
    private static let cursorDocument = "query { cursor }"

    /// The name of the cursor in the answer of ``cursorDocument``.
    private static let cursorMember = "cursor"

    /// The variable of ``changesDocument`` that takes the cursor.
    private static let afterVariable = "after"

    /// The subscription of the changes after a cursor.
    private static let changesDocument =
        "subscription($after: String) { changes(after: $after) { added changed removed } }"

    /// The text that starts each diagnostic of the follow.
    private static let followLogPrefix = "ConnectionModel: the follow of the session changes "

    /// Starts to follow the session changes of the agent, unless a follow
    /// runs already.
    ///
    /// The call does nothing when the model holds no list, or when the agent
    /// does not serve the session list and the session Trash. The follow runs
    /// in a task of its own. It ends when the agent does not serve the
    /// `sessions` endpoint now, when the agent ends the subscription, and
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
    ///   serve the `sessions` endpoint now, or when the call failed. A failure
    ///   is logged.
    private func subscribeToSessionChanges() async -> SessionChangeSignals? {
        let client = SAHGraphQLClient(connection: self)
        do {
            guard try await servesSessionsEndpoint(client) else { return nil }
            let cursor = try await newestChangeCursor(from: client)
            await makeListsCurrent()
            try Task.checkCancellation()
            return SessionChangeSignals(
                of: client.subscribe(
                    endpoint: Self.sessionsEndpointName,
                    sessionId: nil,
                    document: Self.changesDocument,
                    variables: [Self.afterVariable: cursor]
                ))
        } catch {
            logEndOfTheFollow(because: error)
            return nil
        }
    }

    /// Tells whether the agent serves the `sessions` endpoint now.
    ///
    /// When the agent opens a session while the call waits for the endpoint
    /// list, the list can be older than the session. The call then asks
    /// again.
    ///
    /// - Parameter client: The client of the GraphQL tunnel.
    /// - Returns: `true` when the endpoint list of the agent has it.
    /// - Throws: The error of the agent or of the connection.
    private func servesSessionsEndpoint(_ client: SAHGraphQLClient) async throws -> Bool {
        var countAtRequest: Int
        repeat {
            countAtRequest = openedSessionCount
            if try await client.endpoints().contains(where: { $0.name == Self.sessionsEndpointName }) {
                return true
            }
        } while countAtRequest != openedSessionCount
        return false
    }

    /// Reads the cursor of the newest change of the sessions.
    ///
    /// - Parameter client: The client of the GraphQL tunnel.
    /// - Returns: The cursor, as the variable of the subscription takes it.
    /// - Throws: ``SessionChangesError/noCursor`` when the answer has no
    ///   cursor, or the error of the agent or of the connection.
    private func newestChangeCursor(from client: SAHGraphQLClient) async throws -> JSONValue {
        let result = try await client.execute(
            endpoint: Self.sessionsEndpointName, sessionId: nil, document: Self.cursorDocument)
        guard case .object(let members) = result,
            let cursor = members["data"]?.stringMember(Self.cursorMember)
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
