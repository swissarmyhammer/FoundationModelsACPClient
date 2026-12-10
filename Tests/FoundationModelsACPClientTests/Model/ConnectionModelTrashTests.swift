import Foundation
import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of the session Trash of `ConnectionModel`: `canTrashSessions`,
// `refreshTrashedSessions(cwd:)`, `trashSession(_:)`, `putBackSession(_:)`,
// `emptyTrash(_:)`, and `deleteSession(_:)` on an agent with the Trash.
//
// A `TrashStubAgent` on the real ACP wire holds the live and the trashed
// sessions, so each test reads the state of the agent and the lists of the
// model after the call returns. A race test holds a page of the agent at a
// gate, and each wait ends at an event. No test waits for a time.

/// The fixtures of the session Trash tests.
private enum TrashFixtures {
    /// The working directory of each session.
    static let workingDirectory = AbsolutePath(rawValue: "/work")

    /// A live session.
    static let liveId = SessionId(rawValue: "live-1")

    /// A second live session, so that the session list has more than one
    /// page.
    static let otherLiveId = SessionId(rawValue: "live-2")

    /// A trashed session.
    static let trashedId = SessionId(rawValue: "trashed-1")

    /// A second trashed session, so that the Trash has more than one page.
    static let otherTrashedId = SessionId(rawValue: "trashed-2")

    /// The session that `session/new` makes.
    static let newId = SessionId(rawValue: "new-1")

    /// A session id that the agent does not have.
    static let unknownId = SessionId(rawValue: "unknown-1")

    /// The `_meta` of each listed session: one vendor member, which a Put
    /// Back must keep.
    static let vendorMeta = JSONValue.object(["vendor.example/tag": .string("kept")])

    /// The text of the warning for a repeated cursor of the Trash list.
    static let repeatedCursorWarning = "a second time"

    /// The number of `session/list` requests of a Trash list that stops at a
    /// repeated cursor: the first page, and the page of the first cursor.
    static let requestsBeforeTheRepeat = 2

    /// Gives a listed session in ``workingDirectory``, with ``vendorMeta``.
    ///
    /// - Parameter sessionId: The id of the session.
    /// - Returns: The session information.
    static func info(_ sessionId: SessionId) -> SessionInfo {
        SessionInfo(cwd: workingDirectory, sessionId: sessionId, meta: vendorMeta)
    }

    /// Gives the error of a call that the agent does not advertise.
    ///
    /// - Parameter method: The method of the call.
    /// - Returns: The error.
    static func unsupported(_ method: String) -> ConnectionModelError {
        ConnectionModelError.unsupported(method: method)
    }

    /// The connected model of a test, and the state of its agent.
    @MainActor
    struct Connected {
        /// The model under test.
        let model: ConnectionModel

        /// The state of the agent.
        let store: TrashStore

        /// The agent-side connection. The test holds it so the agent end
        /// outlives the test body.
        let agentConnection: AgentSideConnection

        /// The filter of each `session/list` request that the agent got, in
        /// arrival order.
        func listFilters() throws -> [SAH.TrashFilter] {
            try store.listRequests.map { try SAH.TrashFilter.extract(from: $0.meta) }
        }
    }

    /// Connects a new model to a ``TrashStubAgent`` with two live and two
    /// trashed sessions, and initializes it.
    ///
    /// - Parameters:
    ///   - options: The choices of the test for the agent.
    ///   - logger: The diagnostic sink of the model.
    /// - Returns: The connected model and the state of its agent.
    /// - Throws: Whatever the setup or `initialize` threw.
    @MainActor
    static func connect(
        options: TrashStore.Options = TrashStore.Options(),
        logger: ACPLogger = .disabled
    ) async throws -> Connected {
        let store = try TrashStore(
            live: [info(liveId), info(otherLiveId)],
            trashed: [info(trashedId), info(otherTrashedId)],
            options: options
        )
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await AgentSideConnection(
            stream: agentEnd,
            requestTimeLimit: inProcessRequestTimeLimit
        ) { _ in
            TrashStubAgent(store: store, newSessionId: newId)
        }
        let model = ConnectionModel(coalescingCadence: .zero, logger: logger)
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        _ = try await model.initialize(makeInitializeRequest())
        return Connected(model: model, store: store, agentConnection: agentConnection)
    }
}

/// The session Trash tests of the connection model, in one suite so that
/// `swift test --filter ConnectionModelTrashTests` selects them.
@MainActor
@Suite
struct ConnectionModelTrashTests {
    // MARK: - Capability

    @Test func anAgentThatAdvertisesTheTrashCanTrashSessions() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        #expect(connected.model.canTrashSessions)
    }

    @Test func anAgentWithNoTrashFlagCannotTrashSessions() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(advertisesTrash: false))
        defer { await connected.model.disconnectAtEnd() }

        #expect(!connected.model.canTrashSessions)
    }

    // MARK: - Trashed session

    @Test func aTrashedSessionReadsItsTrashTime() throws {
        var info = TrashFixtures.info(TrashFixtures.trashedId)
        info.meta = try SAH.Trashed(at: TrashStubAgent.trashTime).inject(into: info.meta)

        #expect(TrashedSession(info: info).trashedAt == TrashStubAgent.trashTime)
    }

    @Test func aSessionWithNoTrashTimeHasNoTrashTime() {
        #expect(TrashedSession(info: TrashFixtures.info(TrashFixtures.trashedId)).trashedAt == nil)
    }

    @Test func aSessionWithATrashTimeThatIsNotValidHasNoTrashTime() {
        let meta = JSONValue.object([SAH.metaKey: .object([SAH.Trashed.metaKey: .object(["at": .string("yesterday")])])])
        let info = SessionInfo(cwd: TrashFixtures.workingDirectory, sessionId: TrashFixtures.trashedId, meta: meta)

        #expect(TrashedSession(info: info).trashedAt == nil)
    }

    // MARK: - Lists

    @Test func theTrashListHoldsEachTrashedSessionOfEachPage() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.trashedId, TrashFixtures.otherTrashedId])
    }

    @Test func eachTrashedSessionHasTheTrashTimeOfTheAgent() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        #expect(connected.model.trashedSessions.map(\.trashedAt) == [TrashStubAgent.trashTime, TrashStubAgent.trashTime])
    }

    @Test func theTrashListAsksTheAgentForOnlyTheTrashedSessions() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        #expect(try connected.listFilters() == [.only, .only])
    }

    @Test func eachPageOfTheTrashListSendsTheWorkingDirectory() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions(cwd: TrashFixtures.workingDirectory)

        #expect(connected.store.listRequests.map(\.cwd) == [TrashFixtures.workingDirectory, TrashFixtures.workingDirectory])
    }

    @Test func theSessionListSendsNoTrashFilter() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()

        #expect(connected.store.listRequests.allSatisfy { ExtensionMeta.payload(JSONValue.self, in: $0.meta, member: SAH.metaKey) == nil })
    }

    @Test func theSessionListHoldsNoTrashedSession() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()
        try await connected.model.loadMoreSessions()

        #expect(connected.model.sessions.map(\.sessionId) == [TrashFixtures.liveId, TrashFixtures.otherLiveId])
    }

    @Test func theTrashListWithNoTrashCapabilityThrowsUnsupportedAndSendsNothing() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(advertisesTrash: false))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: TrashFixtures.unsupported(ClientRequestSpan.Method.listSessions)) {
            try await connected.model.refreshTrashedSessions()
        }
        // A second initialize makes a round trip after the refused call, so
        // a request that went out would be in the record before its answer.
        _ = try await connected.model.initialize(makeInitializeRequest())

        #expect(connected.store.listRequests.isEmpty)
    }

    @Test func theTrashListWithNoListCapabilityThrowsUnsupported() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(capabilities: AgentCapabilities()))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: TrashFixtures.unsupported(ClientRequestSpan.Method.listSessions)) {
            try await connected.model.refreshTrashedSessions()
        }
    }

    @Test func aTrashListWithARepeatedCursorStopsAtTheRepeat() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(repeatsTrashCursor: true))
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        #expect(connected.store.listRequests.count == TrashFixtures.requestsBeforeTheRepeat)
    }

    @Test func aTrashListWithARepeatedCursorLogsOneWarning() async throws {
        let messages = ThreadSafeBuffer<String>()
        let connected = try await TrashFixtures.connect(
            options: TrashStore.Options(repeatsTrashCursor: true),
            logger: ACPLogger { messages.append($0) }
        )
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        #expect(messages.elements.filter { $0.contains(TrashFixtures.repeatedCursorWarning) }.count == 1)
    }

    @Test func aTrashListRefreshThatStartsLaterGivesTheList() async throws {
        let gate = UpdateGate()
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(listGates: [.only: gate]))
        defer { await connected.model.disconnectAtEnd() }
        let first = Task { [model = connected.model] in try await model.refreshTrashedSessions() }
        let firstEnd = TaskEnd(of: first)
        try await waitUntil { connected.store.listRequests.count == 1 } orFailWhen: { firstEnd.hasEnded }
        // Another client deletes a trashed session between the two
        // refreshes, so the two refreshes see two different Trashes.
        try connected.store.emptyBehindTheClient([TrashFixtures.trashedId])
        let second = Task { [model = connected.model] in try await model.refreshTrashedSessions() }
        let secondEnd = TaskEnd(of: second)
        try await waitUntil { connected.store.listRequests.count == 2 } orFailWhen: { secondEnd.hasEnded }

        gate.open()
        try await first.value
        try await second.value

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.otherTrashedId])
    }

    // MARK: - Trash

    @Test func aTrashRemovesTheSessionFromTheSessionList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshSessions()

        try await connected.model.trashSession(TrashFixtures.liveId)

        #expect(!connected.model.sessions.contains { $0.sessionId == TrashFixtures.liveId })
    }

    @Test func aTrashPutsTheSessionInTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        try await connected.model.trashSession(TrashFixtures.liveId)

        #expect(connected.model.trashedSessions.first?.id == TrashFixtures.liveId)
    }

    @Test func aTrashLoadsTheTrashListAgainWithItsWorkingDirectory() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions(cwd: TrashFixtures.workingDirectory)

        try await connected.model.trashSession(TrashFixtures.liveId)

        #expect(connected.store.listRequests.last?.cwd == TrashFixtures.workingDirectory)
    }

    @Test func aTrashOfAnOpenSessionSendsCloseBeforeTheTrash() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        _ = try await connected.model.newSession(NewSessionRequest(cwd: TrashFixtures.workingDirectory))

        try await connected.model.trashSession(TrashFixtures.newId)

        let closeThenTrash = [ClientRequestSpan.Method.closeSession, SAH.Trash.Method.trash]
        #expect(Array(connected.store.receivedMethods.suffix(closeThenTrash.count)) == closeThenTrash)
    }

    @Test func aTrashOfAnOpenSessionClosesItsModel() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        let session = try await connected.model.newSession(NewSessionRequest(cwd: TrashFixtures.workingDirectory))

        try await connected.model.trashSession(TrashFixtures.newId)

        #expect(session.isClosed)
    }

    @Test func aTrashWithNoCapabilityThrowsUnsupportedAndSendsNothing() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(advertisesTrash: false))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: TrashFixtures.unsupported(ClientRequestSpan.Method.trashSession)) {
            try await connected.model.trashSession(TrashFixtures.liveId)
        }
        _ = try await connected.model.initialize(makeInitializeRequest())

        #expect(!connected.store.receivedMethods.contains(SAH.Trash.Method.trash))
    }

    @Test func aTrashOfASessionThatTheAgentDoesNotHaveThrowsSessionNotFound() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: SessionNotFoundError(sessionId: TrashFixtures.unknownId)) {
            try await connected.model.trashSession(TrashFixtures.unknownId)
        }
    }

    @Test func aSessionPageHeldDuringATrashDoesNotBringTheSessionBack() async throws {
        let gate = UpdateGate()
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(listGates: [.exclude: gate]))
        defer { await connected.model.disconnectAtEnd() }
        let refreshing = Task { [model = connected.model] in try await model.refreshSessions() }
        let refreshEnd = TaskEnd(of: refreshing)
        try await waitUntil { connected.store.listRequests.count == 1 } orFailWhen: { refreshEnd.hasEnded }
        let trashing = Task { [model = connected.model] in try await model.trashSession(TrashFixtures.liveId) }
        let trashEnd = TaskEnd(of: trashing)
        try await waitUntil { connected.store.listRequests.count == 2 } orFailWhen: { trashEnd.hasEnded }

        gate.open()
        try await refreshing.value
        try await trashing.value

        #expect(!connected.model.sessions.contains { $0.sessionId == TrashFixtures.liveId })
    }

    @Test func aTrashAnsweredWithAuthenticationRequiredRecordsTheAuthState() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(requiresAuthentication: true))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: RequestError.authenticationRequired) {
            try await connected.model.trashSession(TrashFixtures.liveId)
        }

        #expect(connected.model.authState == .required([]))
    }

    // MARK: - Put Back

    @Test func aPutBackRemovesTheSessionFromTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        try await connected.model.putBackSession(TrashFixtures.trashedId)

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.otherTrashedId])
    }

    @Test func aPutBackShowsTheSessionInTheSessionListWithEachLoadedPage() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshSessions()
        try await connected.model.loadMoreSessions()

        try await connected.model.putBackSession(TrashFixtures.trashedId)

        #expect(connected.model.sessions.map(\.sessionId) == [TrashFixtures.trashedId, TrashFixtures.liveId])
    }

    @Test func aPutBackKeepsTheOtherMetaOfTheSession() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshSessions()

        try await connected.model.putBackSession(TrashFixtures.trashedId)

        #expect(connected.model.sessions.first?.meta == TrashFixtures.vendorMeta)
    }

    @Test func aPutBackSendsNoListWhenTheModelHoldsNoList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.putBackSession(TrashFixtures.trashedId)

        #expect(connected.store.listRequests.isEmpty)
    }

    @Test func aPutBackWithNoCapabilityThrowsUnsupportedAndSendsNothing() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(advertisesTrash: false))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: TrashFixtures.unsupported(ClientRequestSpan.Method.putBackSession)) {
            try await connected.model.putBackSession(TrashFixtures.trashedId)
        }
        _ = try await connected.model.initialize(makeInitializeRequest())

        #expect(connected.store.trashedIds == [TrashFixtures.trashedId, TrashFixtures.otherTrashedId])
    }

    @Test func aPutBackOfASessionThatAnotherClientDeletedThrowsSessionNotFound() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try connected.store.emptyBehindTheClient([TrashFixtures.trashedId])

        await #expect(throws: SessionNotFoundError(sessionId: TrashFixtures.trashedId)) {
            try await connected.model.putBackSession(TrashFixtures.trashedId)
        }
    }

    @Test func aPutBackOfASessionThatAnotherClientDeletedRemovesItFromTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()
        try connected.store.emptyBehindTheClient([TrashFixtures.trashedId])

        await #expect(throws: (any Error).self) { try await connected.model.putBackSession(TrashFixtures.trashedId) }

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.otherTrashedId])
    }

    @Test func aTrashListHeldDuringAPutBackEndsWithTheTrashOfTheAgent() async throws {
        let gate = UpdateGate()
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(listGates: [.only: gate]))
        defer { await connected.model.disconnectAtEnd() }
        let refreshing = Task { [model = connected.model] in try await model.refreshTrashedSessions() }
        let refreshEnd = TaskEnd(of: refreshing)
        try await waitUntil { connected.store.listRequests.count == 1 } orFailWhen: { refreshEnd.hasEnded }
        let puttingBack = Task { [model = connected.model] in try await model.putBackSession(TrashFixtures.trashedId) }
        let putBackEnd = TaskEnd(of: puttingBack)
        try await waitUntil { connected.store.listRequests.count == 2 } orFailWhen: { putBackEnd.hasEnded }

        gate.open()
        try await refreshing.value
        try await puttingBack.value

        #expect(connected.model.trashedSessions.map(\.id) == connected.store.trashedIds)
    }

    @Test func aPutBackAnsweredWithAuthenticationRequiredRecordsTheAuthState() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(requiresAuthentication: true))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: RequestError.authenticationRequired) {
            try await connected.model.putBackSession(TrashFixtures.trashedId)
        }

        #expect(connected.model.authState == .required([]))
    }

    // MARK: - Empty Trash

    @Test func anEmptyTrashWithNoIdsDeletesEachTrashedSessionOfTheAgent() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.emptyTrash()

        #expect(connected.store.trashedIds.isEmpty)
    }

    @Test func anEmptyTrashWithNoIdsEmptiesTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        try await connected.model.emptyTrash()

        #expect(connected.model.trashedSessions.isEmpty)
    }

    @Test func anEmptyTrashWithIdsDeletesOnlyThoseSessionsOfTheAgent() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.emptyTrash([TrashFixtures.trashedId])

        #expect(connected.store.trashedIds == [TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashWithIdsRemovesOnlyThoseFromTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        try await connected.model.emptyTrash([TrashFixtures.trashedId])

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashWithAnEmptyListDeletesNoSession() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.emptyTrash([])

        #expect(connected.store.trashedIds == [TrashFixtures.trashedId, TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashOfASessionThatIsNotTrashedThrowsNotTrashed() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try connected.store.putBackBehindTheClient(TrashFixtures.trashedId)

        await #expect(throws: SAH.Trash.EmptyTrashError.notTrashed(sessionIds: [TrashFixtures.trashedId])) {
            try await connected.model.emptyTrash([TrashFixtures.trashedId])
        }
    }

    @Test func anEmptyTrashOfASessionThatIsNotTrashedRemovesItFromTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()
        try connected.store.putBackBehindTheClient(TrashFixtures.trashedId)

        await #expect(throws: (any Error).self) { try await connected.model.emptyTrash([TrashFixtures.trashedId]) }

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashOfASessionThatIsNotTrashedShowsItInTheSessionList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshSessions()
        try connected.store.putBackBehindTheClient(TrashFixtures.trashedId)

        await #expect(throws: (any Error).self) { try await connected.model.emptyTrash([TrashFixtures.trashedId]) }

        #expect(connected.model.sessions.first?.sessionId == TrashFixtures.trashedId)
    }

    @Test func anEmptyTrashOfALiveTreeThrowsLiveSession() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(liveTrees: [TrashFixtures.trashedId]))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: SAH.Trash.EmptyTrashError.liveSession(sessionIds: [TrashFixtures.trashedId])) {
            try await connected.model.emptyTrash()
        }
    }

    @Test func anEmptyTrashOfALiveTreeKeepsTheTrashList() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(liveTrees: [TrashFixtures.trashedId]))
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        await #expect(throws: (any Error).self) { try await connected.model.emptyTrash() }

        #expect(connected.model.trashedSessions.map(\.id) == [TrashFixtures.trashedId, TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashWithNoCapabilityThrowsUnsupportedAndSendsNothing() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(advertisesTrash: false))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: TrashFixtures.unsupported(ClientRequestSpan.Method.emptyTrash)) {
            try await connected.model.emptyTrash()
        }
        _ = try await connected.model.initialize(makeInitializeRequest())

        #expect(connected.store.trashedIds == [TrashFixtures.trashedId, TrashFixtures.otherTrashedId])
    }

    @Test func anEmptyTrashAnsweredWithAuthenticationRequiredRecordsTheAuthState() async throws {
        let connected = try await TrashFixtures.connect(options: TrashStore.Options(requiresAuthentication: true))
        defer { await connected.model.disconnectAtEnd() }

        await #expect(throws: RequestError.authenticationRequired) {
            try await connected.model.emptyTrash()
        }

        #expect(connected.model.authState == .required([]))
    }

    // MARK: - Delete on an agent with the Trash

    @Test func aDeleteOnAnAgentWithTheTrashLoadsTheTrashListAgain() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        try await connected.model.deleteSession(TrashFixtures.liveId)

        #expect(connected.model.trashedSessions.first?.id == TrashFixtures.liveId)
    }

    // MARK: - New connection

    @Test func aNewConnectionForgetsTheTrashList() async throws {
        let connected = try await TrashFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshTrashedSessions()

        _ = await connected.model.connect(over: InMemoryTransport.pair().0, requestTimeLimit: inProcessRequestTimeLimit)

        #expect(connected.model.trashedSessions.isEmpty)
    }
}
