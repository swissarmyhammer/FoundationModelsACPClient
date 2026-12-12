import FoundationModelsACP

// The session Trash of `ConnectionModel`: the SAH extension `SAH.Trash`.
//
// The agent advertises the Trash with `_meta.sah.trash = true` in its
// `initialize` answer. Then:
//
// - `sessions` stays the list of the live sessions: `session/list` with no
//   filter gives no trashed session.
// - `trashedSessions` is the list of the Trash: `session/list` with the
//   filter `_meta.sah.trash = "only"`, each item with its trash time.
// - `trashSession(_:)`, `putBackSession(_:)` and `emptyTrash(_:)` send the
//   `_sah/session/*` requests. After the agent did the work, each call
//   changes the two lists at once, and then loads again each list that the
//   model holds. Thus each list is current, also when a refresh was in
//   flight during the call.
// - A change that the model did not make comes through the follow of the
//   session changes (`ConnectionModel+SessionChanges.swift`), which loads
//   the lists again too.
//
// Each request goes out through `sendRecordingAuth(_:through:)`, as the
// requests of the session list do. The calls throw untyped errors, as each
// other call of the model does: a call can throw the errors of the model, of
// the agent, and of the connection.

extension ConnectionModel {
    /// The name of the Trash list in the warning for a repeated session.
    private static let trashedSessionsListName = "ConnectionModel.trashedSessions"

    // MARK: - Capability

    /// Tells whether the agent serves the session Trash: `_meta.sah.trash`
    /// of its `initialize` answer is `true`. It is `false` before
    /// ``initialize(_:)`` succeeds.
    public var canTrashSessions: Bool {
        sah?.trash == true
    }

    // MARK: - Trash list

    /// Sends `session/list` with the filter `_meta.sah.trash = "only"`, and
    /// replaces ``trashedSessions`` with each trashed session of each page.
    ///
    /// The call loads each page, so the list is the whole Trash. This is
    /// different from ``refreshSessions(cwd:)``, which loads one page: a
    /// Trash view shows the whole Trash, and Empty Trash acts on the whole
    /// Trash. The call keeps `cwd`, and each later call of the
    /// session Trash loads the list again with it. When a second refresh
    /// starts while this one runs, the result of the second refresh replaces
    /// the result of this one. After the load, the model follows the session
    /// changes of the agent. When an earlier follow ended, the call starts it
    /// again. ``sessions`` tells each call that does so.
    ///
    /// - Parameter cwd: The working directory to filter the trashed sessions
    ///   by, or `nil` for each trashed session.
    /// - Throws: ``ConnectionModelError/unsupported(method:)`` with
    ///   `session/list` when ``canListSessions`` or ``canTrashSessions`` is
    ///   `false`, so the call sends nothing; `ConnectionError.closed` when no
    ///   connection is open; or the error of the agent or of the connection.
    ///   On an error, ``trashedSessions`` does not change.
    public func refreshTrashedSessions(cwd: AbsolutePath? = nil) async throws {
        try requireTrashList()
        let connection = try openConnection()
        let query = TrashListQuery(workingDirectory: cwd)
        trashListQuery = query
        try await loadTrashList(query, over: connection)
        followSessionChanges()
    }

    /// Throws when the agent does not serve the Trash list.
    ///
    /// - Throws: ``ConnectionModelError/unsupported(method:)`` with
    ///   `session/list` when ``canListSessions`` or ``canTrashSessions`` is
    ///   `false`.
    private func requireTrashList() throws {
        try requireCapability(canListSessions && canTrashSessions, method: ClientRequestSpan.Method.listSessions)
    }

    /// Loads each page of the Trash list, and puts the trashed sessions in
    /// ``trashedSessions`` when no other load of the list started in the
    /// meantime.
    ///
    /// The load stops at the last page. When the agent gives a cursor a
    /// second time, the load stops there and logs one warning, so that an
    /// agent that repeats a cursor does not make the load go on for ever.
    ///
    /// - Parameters:
    ///   - query: The query of the list.
    ///   - connection: The connection that sends the requests.
    /// - Throws: The error of the agent or of the connection.
    private func loadTrashList(_ query: TrashListQuery, over connection: ClientSideConnection) async throws {
        trashListGeneration += 1
        let generation = trashListGeneration
        let filter = try SAH.TrashFilter.only.inject(into: nil)
        var listed: [SessionInfo] = []
        var cursor: SessionListCursor?
        var sentCursors: Set<SessionListCursor> = []
        while true {
            let request = ListSessionsRequest(cursor: cursor, cwd: query.workingDirectory, meta: filter)
            let page = try await sendRecordingAuth(request) { try await connection.listSessions($0) }
            guard generation == trashListGeneration else { return }
            listed += page.sessions
            guard let next = page.nextCursor else { break }
            guard sentCursors.insert(next).inserted else {
                connectionLogger.log(
                    "ConnectionModel: the agent gave the Trash list cursor \(next.rawValue) a second time, "
                        + "so the model stops the load of the Trash list there"
                )
                break
            }
            cursor = next
        }
        trashListGeneration += 1
        trashedSessions = listed.map(TrashedSession.init(info:))
            .keepingLastOfEachID(in: Self.trashedSessionsListName, warningTo: connectionLogger)
    }

    /// Removes sessions from ``trashedSessions``.
    ///
    /// - Parameter sessionIds: The sessions to remove.
    private func removeFromTrashList(_ sessionIds: [SessionId]) {
        trashedSessions.removeAll { sessionIds.contains($0.id) }
    }

    // MARK: - Current lists

    /// Loads again each list that the model holds, after a change of the
    /// sessions of the agent: a call of this model, or a change that the
    /// agent told.
    ///
    /// The session list loads again with the working directory of its last
    /// refresh and with as many pages as it held. The Trash list loads again
    /// with its last query. Each load starts a new generation of its list,
    /// so a page of a load that was in flight does not change the list. A
    /// call that comes while another call loads waits for it.
    ///
    /// The agent already did the change. Thus a failure of a load does not
    /// make the caller fail: the model logs one warning for it, and the list
    /// keeps the change that the caller made.
    func makeListsCurrent() async {
        await logFailure(ofReloading: "held lists") {
            try await self.listReloadTurns.run(for: .allHeldLists) { await self.reloadHeldLists() }
        }
    }

    /// Loads again each list that the model holds, one after the other. A
    /// failure of one load is logged, and does not stop the next load.
    private func reloadHeldLists() async {
        if heldSessionList != nil, canListSessions {
            await logFailure(ofReloading: "session list") { try await self.reloadSessionList() }
        }
        if let trashListQuery, canListSessions, canTrashSessions {
            await logFailure(ofReloading: "Trash list") {
                try await self.loadTrashList(trashListQuery, over: try self.openConnection())
            }
        }
    }

    /// Loads the session list again: the first page, and then the next
    /// pages, up to the number of pages that the list held.
    ///
    /// - Throws: The error of the agent or of the connection.
    private func reloadSessionList() async throws {
        let pageCount = heldSessionList?.pagesToReload ?? 1
        try await refreshSessions(cwd: sessionListWorkingDirectory)
        for _ in 1..<pageCount where hasMoreSessions {
            try await loadMoreSessions()
        }
    }

    /// Runs one load of a list again, and logs one warning when it fails.
    ///
    /// - Parameters:
    ///   - list: The name of the list, for the warning.
    ///   - load: Loads the list.
    private func logFailure(ofReloading list: String, _ load: () async throws -> Void) async {
        do {
            try await load()
        } catch {
            connectionLogger.log(
                "ConnectionModel: the sessions of the agent changed, but the load of the \(list) again failed: \(error)"
            )
        }
    }

    /// Forgets the lists of the last connection: stops the follow of the
    /// session changes, empties ``trashedSessions``, and forgets the queries
    /// of the two lists, so that no call of the session Trash loads a list of
    /// the last agent.
    func forgetListsOfTheLastConnection() {
        stopFollowingSessionChanges()
        heldSessionList = nil
        trashListQuery = nil
        trashListGeneration += 1
        trashedSessions = []
    }

    // MARK: - Trash

    /// Sends `_sah/session/trash` for a session: the agent moves it to the
    /// Trash.
    ///
    /// When the session is open, the call first closes it with
    /// ``close(_:)``. Thus the agent gets `session/close` before the trash,
    /// and the model of the session is closed. When the close fails, the
    /// call sends no trash. After the trash, the call removes the session
    /// from ``sessions``, and loads again each list that the model holds, so
    /// that ``trashedSessions`` has the session with the trash time of the
    /// agent.
    ///
    /// - Parameter sessionId: The id of the session to move to the Trash.
    /// - Throws: ``SubagentSessionError/notPermitted(operation:)`` for a
    ///   child session; ``ConnectionModelError/unsupported(method:)`` when
    ///   ``canTrashSessions`` is `false`, so the call sends nothing;
    ///   ``SessionNotFoundError`` when the agent does not have the session;
    ///   `ConnectionError.closed` when no connection is open; or each other
    ///   error of the agent or of the connection. On an error, the item stays
    ///   in ``sessions``. A failure of a load again after the trash does not
    ///   make the call fail.
    public func trashSession(_ sessionId: SessionId) async throws {
        try refuseChild(sessionId, operation: ClientRequestSpan.Method.trashSession)
        try requireCapability(canTrashSessions, method: ClientRequestSpan.Method.trashSession)
        let connection = try openConnection()
        if let open = session(for: sessionId) {
            try await close(open)
        }
        _ = try await sendTrashCall(SAH.Trash.TrashRequest(sessionId: sessionId)) {
            try await connection.trashSession($0)
        }
        sessions.removeAll { $0.sessionId == sessionId }
        await makeListsCurrent()
    }

    // MARK: - Put Back

    /// Sends `_sah/session/putBack` for a session: the agent moves it from
    /// the Trash back to the live sessions.
    ///
    /// After the put back, the call removes the session from
    /// ``trashedSessions``, and loads again each list that the model holds.
    /// The session list loads with as many pages as it held, so the session
    /// shows in the order of the agent when it is in these pages.
    ///
    /// - Parameter sessionId: The id of the session to put back.
    /// - Throws: ``ConnectionModelError/unsupported(method:)`` when
    ///   ``canTrashSessions`` is `false`, so the call sends nothing;
    ///   ``SessionNotFoundError`` when the agent does not have the session;
    ///   `ConnectionError.closed` when no connection is open; or each other
    ///   error of the agent or of the connection. A failure of a load again
    ///   after the put back does not make the call fail.
    public func putBackSession(_ sessionId: SessionId) async throws {
        try requireCapability(canTrashSessions, method: ClientRequestSpan.Method.putBackSession)
        let connection = try openConnection()
        _ = try await sendTrashCall(SAH.Trash.PutBackRequest(sessionId: sessionId)) {
            try await connection.putBackSession($0)
        }
        removeFromTrashList([sessionId])
        await makeListsCurrent()
    }

    // MARK: - Empty Trash

    /// Sends `_sah/session/emptyTrash`: the agent deletes trashed sessions
    /// for ever. This is the only call that deletes a session for ever.
    ///
    /// With no ids, the agent empties the whole Trash. With ids ("Delete
    /// Immediately"), the agent deletes only these sessions. An empty list
    /// deletes no session. After the empty, the call removes the deleted
    /// sessions from ``trashedSessions``, and loads again each list that the
    /// model holds.
    ///
    /// The agent refuses the whole call when an id is not in the Trash, or
    /// when the tree of an id still has a live session. Then it deletes no
    /// session, and the call throws the typed ``SAH/Trash/EmptyTrashError``.
    /// For ``SAH/Trash/EmptyTrashError/notTrashed(sessionIds:)``, the call
    /// also removes those ids from ``trashedSessions``, and loads again each
    /// list that the model holds: the sessions are live again.
    ///
    /// - Parameter sessionIds: The sessions to delete, or `nil` to empty the
    ///   whole Trash.
    /// - Throws: ``SAH/Trash/EmptyTrashError`` when the agent refuses the
    ///   call; ``SessionNotFoundError`` when the agent does not have a
    ///   session; ``ConnectionModelError/unsupported(method:)`` when
    ///   ``canTrashSessions`` is `false`, so the call sends nothing;
    ///   `ConnectionError.closed` when no connection is open; or each other
    ///   error of the agent or of the connection. A failure of a load again
    ///   after the empty does not make the call fail. The throws clause is
    ///   not typed, as in each other call of the model, because the call
    ///   throws the errors of the model, of the agent and of the connection.
    public func emptyTrash(_ sessionIds: [SessionId]? = nil) async throws {
        try requireCapability(canTrashSessions, method: ClientRequestSpan.Method.emptyTrash)
        let connection = try openConnection()
        let listedBeforeTheEmpty = trashedSessions.map(\.id)
        _ = try await sendTrashCall(SAH.Trash.EmptyTrashRequest(sessionIds: sessionIds)) {
            try await connection.emptyTrash($0)
        }
        removeFromTrashList(sessionIds ?? listedBeforeTheEmpty)
        await makeListsCurrent()
    }

    // MARK: - Errors

    /// Sends one request of the session Trash, as
    /// ``sendRecordingAuth(_:through:)`` does, and gives a typed error for
    /// each error of the Trash.
    ///
    /// - Parameters:
    ///   - message: The request.
    ///   - send: Sends the request.
    /// - Returns: The value of `send`.
    /// - Throws: The error of ``trashCallFailure(from:)`` for an error of the
    ///   agent, or each other error of `send`.
    private func sendTrashCall<Message: TracedClientMessage, Output>(
        _ message: Message,
        through send: nonisolated(nonsending) (Message) async throws -> Output
    ) async throws -> Output {
        do {
            return try await sendRecordingAuth(message, through: send)
        } catch let error as RequestError {
            throw await trashCallFailure(from: error)
        }
    }

    /// Gives the error that a call of the session Trash throws for an error
    /// of the agent, and makes the lists agree with the error.
    ///
    /// - ``SAH/Trash/EmptyTrashError/notTrashed(sessionIds:)``: the ids are
    ///   live again. The call removes them from ``trashedSessions``, and
    ///   loads again each list that the model holds.
    /// - ``SAH/Trash/EmptyTrashError/liveSession(sessionIds:)``: no list
    ///   changes.
    /// - ``SessionNotFoundError``: the agent does not have the session. The
    ///   call removes it from ``sessions`` and from ``trashedSessions``.
    ///
    /// - Parameter error: The error of the agent.
    /// - Returns: The typed error, or `error` when it is not an error of the
    ///   session Trash.
    private func trashCallFailure(from error: RequestError) async -> any Error {
        if let refusal = SAH.Trash.EmptyTrashError(error) {
            if case .notTrashed(let sessionIds) = refusal {
                removeFromTrashList(sessionIds)
                await makeListsCurrent()
            }
            return refusal
        }
        if let notFound = SessionNotFoundError(error) {
            sessions.removeAll { $0.sessionId == notFound.sessionId }
            removeFromTrashList([notFound.sessionId])
            return notFound
        }
        return error
    }
}
