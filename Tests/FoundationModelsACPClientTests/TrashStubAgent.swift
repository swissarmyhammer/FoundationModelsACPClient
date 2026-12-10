import Foundation
import FoundationModelsACP
import Synchronization

@testable import FoundationModelsACPClient

/// A stub agent with an in-memory session Trash.
///
/// The agent holds live sessions and trashed sessions. It serves
/// `session/list` with the filter in `_meta.sah.trash` of the request, one
/// page of ``pageSize`` items at a time, and the three `_sah/session/*`
/// methods of the Trash with the rules of the SAH wire:
///
/// - `_sah/session/trash` moves a live session to the Trash at
///   ``trashTime``.
/// - `_sah/session/putBack` moves a trashed session back to the live
///   sessions.
/// - `_sah/session/emptyTrash` deletes the named trashed sessions, or each
///   trashed session. An id that is live gives `NOT_TRASHED`, and an id in
///   ``TrashStore/Options/liveTrees`` gives `LIVE_SESSION`. A refused call
///   deletes no session.
/// - An id that the agent does not have gives `-32002` with the session id
///   in `data`, for each of the three methods.
///
/// The agent computes each page when its request arrives, and then waits at
/// the gate of the filter of the request, when there is one. Thus a held
/// page shows the sessions of the time of its request.
///
/// With ``TrashStore/Options/sessionsEndpoint``, the agent also serves the
/// `sessions` GraphQL endpoint, which tells the changes of the sessions.
struct TrashStubAgent: Agent {
    /// The time that the agent gives each move to the Trash.
    static let trashTime = Date(timeIntervalSince1970: 1_796_638_530)

    /// The number of sessions in one page of `session/list`.
    static let pageSize = 1

    /// The state of the agent. The test holds the same object, so that it
    /// can read the record and change the sessions behind the client.
    let store: TrashStore

    /// The session that `session/new` makes.
    let newSessionId: SessionId

    var extensionHandlers: ExtensionHandlers {
        var handlers = ExtensionHandlers()
        let store = store
        store.options.sessionsEndpoint?.register(into: &handlers)
        handlers.registerTrash(
            trash: { request in
                try store.serve(SAH.Trash.Method.trash) { try $0.moveToTrash(request.sessionId) }
                return SAH.Trash.TrashResponse()
            },
            putBack: { request in
                try store.serve(SAH.Trash.Method.putBack) { try $0.putBack(request.sessionId) }
                return SAH.Trash.PutBackResponse()
            },
            emptyTrash: { request in
                try store.serve(SAH.Trash.Method.emptyTrash) { try $0.empty(request.sessionIds, liveTrees: store.options.liveTrees) }
                return SAH.Trash.EmptyTrashResponse()
            }
        )
        return handlers
    }

    func initialize(_ params: InitializeRequest) async throws -> InitializeResponse {
        store.record(ClientRequestSpan.Method.initialize)
        let sah = SAH.InitializeMeta(graphql: [], trash: store.options.advertisesTrash ? true : nil)
        return InitializeResponse(
            info: Implementation(name: "trash-stub-agent", version: "0.0.0"),
            protocolVersion: .v2,
            capabilities: store.options.capabilities,
            meta: try sah.inject(into: nil)
        )
    }

    func newSession(_ params: NewSessionRequest) async throws -> NewSessionResponse {
        store.record(ClientRequestSpan.Method.newSession)
        store.addLive(SessionInfo(cwd: params.cwd, sessionId: newSessionId))
        store.options.sessionsEndpoint?.sessionDidOpen()
        return NewSessionResponse(sessionId: newSessionId)
    }

    func listSessions(_ params: ListSessionsRequest) async throws -> ListSessionsResponse {
        let filter = try SAH.TrashFilter.extract(from: params.meta)
        let page = store.page(for: params, filter: filter)
        await store.listGate(of: filter)?.wait()
        return page
    }

    func resumeSession(_ params: ResumeSessionRequest) async throws -> ResumeSessionResponse {
        store.record(ClientRequestSpan.Method.resumeSession)
        return ResumeSessionResponse()
    }

    func closeSession(_ params: CloseSessionRequest) async throws -> CloseSessionResponse {
        store.record(ClientRequestSpan.Method.closeSession)
        return CloseSessionResponse()
    }

    func deleteSession(_ params: DeleteSessionRequest) async throws -> DeleteSessionResponse {
        // An agent with the Trash serves `session/delete` as a move to the
        // Trash.
        try store.serve(ClientRequestSpan.Method.deleteSession) { try $0.moveToTrash(params.sessionId) }
        return DeleteSessionResponse()
    }

    func prompt(_ params: PromptRequest) async throws -> PromptResponse {
        PromptResponse(messageId: MessageId(rawValue: "trash-stub-user-message"))
    }

    func sessionCancel(_ params: CancelSessionNotification) async {}
}

/// The state of a ``TrashStubAgent``, behind a lock. The handlers of the
/// agent run off the main actor, and the test reads the state on it.
final class TrashStore: Sendable {
    /// The choices of a test for the agent.
    struct Options: Sendable {
        /// Tells whether the agent advertises the Trash in `_meta.sah.trash`.
        var advertisesTrash = true

        /// The capabilities that the agent answers `initialize` with.
        var capabilities = AgentCapabilities(session: SessionCapabilities(delete: SessionDeleteCapabilities()))

        /// The trashed sessions whose tree still has a live session.
        var liveTrees: Set<SessionId> = []

        /// Tells whether the agent answers each Trash method with `-32000`
        /// authentication required.
        var requiresAuthentication = false

        /// Tells whether each page of the Trash list gives the same cursor,
        /// so that the list has no last page.
        var repeatsTrashCursor = false

        /// The gate that holds the answer of each `session/list` of a filter
        /// until the test opens it, keyed by that filter.
        var listGates: [SAH.TrashFilter: UpdateGate] = [:]

        /// The `sessions` GraphQL endpoint of the agent, or `nil` for an
        /// agent with no GraphQL tunnel.
        var sessionsEndpoint: SessionsEndpointStub?
    }

    /// The sessions and the record of the agent.
    struct Sessions {
        /// The live sessions, in list order.
        var live: [SessionInfo]

        /// The trashed sessions, in list order.
        var trashed: [SessionInfo]

        /// The method of each request that the agent got, in arrival order.
        var receivedMethods: [String] = []

        /// Each `session/list` request, in arrival order.
        var listRequests: [ListSessionsRequest] = []

        /// The gate that holds the answer of each `session/list` of a filter,
        /// keyed by that filter.
        var listGates: [SAH.TrashFilter: UpdateGate] = [:]
    }

    /// The cursor that each page of the Trash list gives when
    /// ``Options/repeatsTrashCursor`` is `true`.
    static let repeatedCursor = SessionListCursor(rawValue: "1")

    /// The choices of the test.
    let options: Options

    /// The sessions and the record.
    private let state: Mutex<Sessions>

    /// Makes the state with live sessions and trashed sessions.
    ///
    /// - Parameters:
    ///   - live: The live sessions, in list order.
    ///   - trashed: The trashed sessions, in list order. Each one gets
    ///     ``TrashStubAgent/trashTime``.
    ///   - options: The choices of the test.
    /// - Throws: `EncodingError` when a trash time cannot be encoded.
    init(live: [SessionInfo], trashed: [SessionInfo], options: Options = Options()) throws {
        self.options = options
        state = Mutex(Sessions(live: live, trashed: try trashed.map(Self.stamped), listGates: options.listGates))
    }

    /// Gives the gate of the `session/list` answers of a filter.
    ///
    /// - Parameter filter: The filter of the request.
    /// - Returns: The gate, or `nil` when the agent answers at once.
    func listGate(of filter: SAH.TrashFilter) -> UpdateGate? {
        state.withLock { $0.listGates[filter] }
    }

    /// Holds each later `session/list` answer of a filter at a gate.
    ///
    /// - Parameters:
    ///   - filter: The filter of the requests to hold.
    ///   - gate: The gate that the test opens.
    func holdList(of filter: SAH.TrashFilter, at gate: UpdateGate) {
        state.withLock { $0.listGates[filter] = gate }
    }

    /// The method of each request that the agent got, in arrival order.
    var receivedMethods: [String] {
        state.withLock(\.receivedMethods)
    }

    /// Each `session/list` request, in arrival order.
    var listRequests: [ListSessionsRequest] {
        state.withLock(\.listRequests)
    }

    /// The live sessions, in list order.
    var live: [SessionInfo] {
        state.withLock(\.live)
    }

    /// The ids of the trashed sessions, in list order.
    var trashedIds: [SessionId] {
        state.withLock { $0.trashed.map(\.sessionId) }
    }

    /// Records the method of one request.
    ///
    /// - Parameter method: The method.
    func record(_ method: String) {
        state.withLock { $0.receivedMethods.append(method) }
        TestChangeSignal.post()
    }

    /// Records one request of a method, and changes the sessions.
    ///
    /// - Parameters:
    ///   - method: The method of the request.
    ///   - change: Changes the sessions. It throws to refuse the request.
    /// - Throws: `-32000` when ``Options/requiresAuthentication`` is `true`,
    ///   or the error of `change`.
    func serve(_ method: String, _ change: (inout Sessions) throws -> Void) throws {
        defer { TestChangeSignal.post() }
        try state.withLock { sessions in
            sessions.receivedMethods.append(method)
            guard !options.requiresAuthentication else { throw RequestError.authenticationRequired }
            try change(&sessions)
        }
    }

    /// Adds a live session at the end of the live sessions.
    ///
    /// - Parameter info: The session.
    func addLive(_ info: SessionInfo) {
        state.withLock { $0.live.append(info) }
    }

    /// Moves a live session to the Trash behind the client, as another
    /// client does.
    ///
    /// - Parameter sessionId: The session.
    /// - Throws: `-32002` when the agent does not have the session.
    func trashBehindTheClient(_ sessionId: SessionId) throws {
        try state.withLock { try $0.moveToTrash(sessionId) }
    }

    /// Gives a live session a new title behind the client, as another client
    /// does.
    ///
    /// - Parameters:
    ///   - sessionId: The session.
    ///   - title: The new title.
    func renameBehindTheClient(_ sessionId: SessionId, to title: String) {
        state.withLock { sessions in
            for index in sessions.live.indices where sessions.live[index].sessionId == sessionId {
                sessions.live[index].title = title
            }
        }
    }

    /// Moves a trashed session back to the live sessions behind the client,
    /// as another client does.
    ///
    /// - Parameter sessionId: The session.
    /// - Throws: `-32002` when the session is not trashed.
    func putBackBehindTheClient(_ sessionId: SessionId) throws {
        try state.withLock { try $0.putBack(sessionId) }
    }

    /// Deletes trashed sessions behind the client, as another client does.
    ///
    /// - Parameter sessionIds: The sessions.
    /// - Throws: The error of the empty.
    func emptyBehindTheClient(_ sessionIds: [SessionId]) throws {
        try state.withLock { try $0.empty(sessionIds, liveTrees: []) }
    }

    /// Records one `session/list` request, and gives its page: the sessions
    /// of the filter, from the position of the cursor.
    ///
    /// - Parameters:
    ///   - request: The request.
    ///   - filter: The filter of the request.
    /// - Returns: The page.
    func page(for request: ListSessionsRequest, filter: SAH.TrashFilter) -> ListSessionsResponse {
        defer { TestChangeSignal.post() }
        return state.withLock { sessions in
            sessions.receivedMethods.append(ClientRequestSpan.Method.listSessions)
            sessions.listRequests.append(request)
            let listed = sessions.listed(by: filter)
            let start = min(request.cursor.flatMap { Int($0.rawValue) } ?? 0, listed.count)
            let end = min(start + TrashStubAgent.pageSize, listed.count)
            let next = end < listed.count ? SessionListCursor(rawValue: String(end)) : nil
            let repeats = options.repeatsTrashCursor && filter == .only
            return ListSessionsResponse(sessions: Array(listed[start..<end]), nextCursor: repeats ? Self.repeatedCursor : next)
        }
    }

    /// Gives a session with the trash time in `_meta.sah.trashed`.
    ///
    /// - Parameter info: The session.
    /// - Returns: The session with the trash time.
    /// - Throws: `EncodingError` when the trash time cannot be encoded.
    fileprivate static func stamped(_ info: SessionInfo) throws -> SessionInfo {
        var stamped = info
        stamped.meta = try SAH.Trashed(at: TrashStubAgent.trashTime).inject(into: info.meta)
        return stamped
    }
}

extension TrashStore.Sessions {
    /// Gives the sessions that a list filter selects: the live sessions,
    /// then the trashed sessions.
    ///
    /// - Parameter filter: The filter of the request.
    /// - Returns: The sessions.
    fileprivate func listed(by filter: SAH.TrashFilter) -> [SessionInfo] {
        switch filter {
        case .exclude: live
        case .only: trashed
        case .include: live + trashed
        }
    }

    /// Moves a live session to the Trash. A session that is already trashed
    /// stays there.
    ///
    /// - Parameter sessionId: The session.
    /// - Throws: `-32002` when the agent does not have the session, or
    ///   `EncodingError` when the trash time cannot be encoded.
    fileprivate mutating func moveToTrash(_ sessionId: SessionId) throws {
        guard let index = live.firstIndex(where: { $0.sessionId == sessionId }) else {
            guard trashed.contains(where: { $0.sessionId == sessionId }) else { throw Self.notFound(sessionId) }
            return
        }
        trashed.insert(try TrashStore.stamped(live.remove(at: index)), at: 0)
    }

    /// Moves a trashed session back to the front of the live sessions, as
    /// the session with the last activity, and removes only its trash time
    /// from `_meta`. A session that is already live stays live.
    ///
    /// - Parameter sessionId: The session.
    /// - Throws: `-32002` when the agent does not have the session.
    fileprivate mutating func putBack(_ sessionId: SessionId) throws {
        guard let index = trashed.firstIndex(where: { $0.sessionId == sessionId }) else {
            guard live.contains(where: { $0.sessionId == sessionId }) else { throw Self.notFound(sessionId) }
            return
        }
        var info = trashed.remove(at: index)
        info.meta = Self.removingTrashTime(from: info.meta)
        live.insert(info, at: 0)
    }

    /// Deletes trashed sessions for ever.
    ///
    /// - Parameters:
    ///   - sessionIds: The sessions to delete, or `nil` for each trashed
    ///     session.
    ///   - liveTrees: The trashed sessions whose tree is live.
    /// - Throws: `-32002` for an id that the agent does not have,
    ///   `NOT_TRASHED` for the live ids, or `LIVE_SESSION` for the ids in
    ///   `liveTrees`. Then the call deletes no session.
    fileprivate mutating func empty(_ sessionIds: [SessionId]?, liveTrees: Set<SessionId>) throws {
        let trashedIds = trashed.map(\.sessionId)
        let targets = sessionIds ?? trashedIds
        let liveIds = live.map(\.sessionId)
        if let unknown = targets.first(where: { !trashedIds.contains($0) && !liveIds.contains($0) }) {
            throw Self.notFound(unknown)
        }
        let notTrashed = targets.filter { !trashedIds.contains($0) }
        guard notTrashed.isEmpty else { throw SAH.Trash.EmptyTrashError.notTrashed(sessionIds: notTrashed) }
        let inLiveTrees = targets.filter { liveTrees.contains($0) }
        guard inLiveTrees.isEmpty else { throw SAH.Trash.EmptyTrashError.liveSession(sessionIds: inLiveTrees) }
        trashed.removeAll { targets.contains($0.sessionId) }
    }

    /// Gives the `-32002` error of a session that the agent does not have,
    /// with the session id in `data`.
    ///
    /// - Parameter sessionId: The session.
    /// - Returns: The error.
    private static func notFound(_ sessionId: SessionId) -> RequestError {
        RequestError(
            code: .resourceNotFound,
            message: RequestError.resourceNotFound(uri: sessionId.rawValue).message,
            data: .object(["sessionId": .string(sessionId.rawValue)])
        )
    }

    /// Removes `_meta.sah.trashed` from a `_meta` value, and keeps each
    /// other member.
    ///
    /// - Parameter meta: The `_meta` value.
    /// - Returns: The value with no trash time.
    private static func removingTrashTime(from meta: JSONValue?) -> JSONValue? {
        guard case .object(var members)? = meta, case .object(var sah)? = members[SAH.metaKey] else { return meta }
        sah[SAH.Trashed.metaKey] = nil
        members[SAH.metaKey] = sah.isEmpty ? nil : .object(sah)
        return .object(members)
    }
}
