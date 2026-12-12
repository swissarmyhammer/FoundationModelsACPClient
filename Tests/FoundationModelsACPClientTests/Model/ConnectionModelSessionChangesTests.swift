import FoundationModelsACP
import Testing

@testable import FoundationModelsACPClient

// The tests of the follow of the session changes: the session list and the
// Trash list of `ConnectionModel` follow the changes that the client did not
// make, for example a trash of another client.
//
// A `TrashStubAgent` with a `SessionsEndpointStub` is on the real ACP wire. A
// test changes the sessions of the agent behind the client, sends the change
// that the feed of the `sessions` group sends, and waits for the lists. Each
// wait ends at an event. No test waits for a time.

/// The fixtures of the session change tests.
private enum SessionChangeFixtures {
    /// The working directory of each session.
    static let workingDirectory = AbsolutePath(rawValue: "/work")

    /// A live session, the first of the session list.
    static let liveId = SessionId(rawValue: "live-1")

    /// A second live session.
    static let otherLiveId = SessionId(rawValue: "live-2")

    /// A trashed session, the first of the Trash list.
    static let trashedId = SessionId(rawValue: "trashed-1")

    /// A second trashed session.
    static let otherTrashedId = SessionId(rawValue: "trashed-2")

    /// The session that `session/new` makes.
    static let newId = SessionId(rawValue: "new-1")

    /// The title of a rename.
    static let newTitle = "A new name"

    /// The number of pages that a test loads to hold two pages.
    static let twoPages = 2

    /// The connected model of a test, its agent and the `sessions` group of
    /// the agent.
    @MainActor
    struct Connected {
        /// The model under test.
        let model: ConnectionModel

        /// The state of the agent.
        let store: TrashStore

        /// The `sessions` group of the agent.
        let endpoint: SessionsEndpointStub

        /// The agent-side connection. The test holds it so the agent end
        /// outlives the test body.
        let agentConnection: AgentSideConnection

        /// Waits until the model sent a number of subscriptions. The end of
        /// the follow is the failure event.
        ///
        /// - Parameter count: The number of subscriptions.
        /// - Throws: ``WaitEndedOnFailure`` when the follow ended first.
        func waitForSubscriptions(_ count: Int = 1) async throws {
            try await waitUntil(
                { endpoint.subscribeRequests.elements.count == count },
                orFailWhen: { model.sessionChangesFollow == nil })
        }

        /// Waits until the lists of the model show a change. The end of the
        /// follow is the failure event.
        ///
        /// - Parameter condition: The condition on the lists.
        /// - Throws: ``WaitEndedOnFailure`` when the follow ended first.
        func waitForLists(_ condition: @escaping @MainActor () -> Bool) async throws {
            try await waitUntil(condition, orFailWhen: { model.sessionChangesFollow == nil })
        }

        /// Waits until the follow ended.
        ///
        /// - Throws: ``WaitEndedOnFailure`` when the connection closed first.
        func waitForTheEndOfTheFollow() async throws {
            try await waitUntil(
                { model.sessionChangesFollow == nil },
                orFailWhen: { model.state != .connected })
        }

        /// Loads the two lists, and waits until the model follows the
        /// changes.
        ///
        /// - Throws: Whatever a load or the wait threw.
        func loadAndFollow() async throws {
            try await model.refreshSessions()
            try await model.refreshTrashedSessions()
            try await waitForSubscriptions()
        }
    }

    /// Connects a new model to a ``TrashStubAgent`` with two live sessions,
    /// two trashed sessions and a `sessions` group, and initializes it.
    ///
    /// - Parameters:
    ///   - listsGroup: Tells whether the endpoint list of the agent has the
    ///     group.
    ///   - advertisesTrash: Tells whether the agent advertises the Trash.
    ///   - cursorGate: The gate that holds the answer of the cursor query of
    ///     the agent, or `nil`.
    ///   - cursorErrorCode: The code of the error that the agent answers the
    ///     cursor query with, or `nil`.
    /// - Returns: The connected model.
    /// - Throws: Whatever the setup or `initialize` threw.
    @MainActor
    static func connect(
        listsGroup: Bool = true,
        advertisesTrash: Bool = true,
        cursorGate: UpdateGate? = nil,
        cursorErrorCode: String? = nil
    ) async throws -> Connected {
        let endpoint = SessionsEndpointStub(
            listsGroup: listsGroup, cursorGate: cursorGate, cursorErrorCode: cursorErrorCode)
        let store = try TrashStore(
            live: [info(liveId), info(otherLiveId)],
            trashed: [info(trashedId), info(otherTrashedId)],
            options: TrashStore.Options(advertisesTrash: advertisesTrash, sessionsEndpoint: endpoint)
        )
        let (clientEnd, agentEnd) = InMemoryTransport.pair()
        let agentConnection = await AgentSideConnection(
            stream: agentEnd, requestTimeLimit: inProcessRequestTimeLimit
        ) { connection in
            endpoint.attach(connection)
            return TrashStubAgent(store: store, newSessionId: newId)
        }
        let model = ConnectionModel(coalescingCadence: .zero)
        _ = await model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)
        _ = try await model.initialize(makeInitializeRequest())
        return Connected(model: model, store: store, endpoint: endpoint, agentConnection: agentConnection)
    }

    /// Gives a listed session in ``workingDirectory``.
    ///
    /// - Parameter sessionId: The id of the session.
    /// - Returns: The session information.
    static func info(_ sessionId: SessionId) -> SessionInfo {
        SessionInfo(cwd: workingDirectory, sessionId: sessionId)
    }
}

/// The tests of the follow of the session changes, in one suite so that
/// `swift test --filter ConnectionModelSessionChangesTests` selects them.
@MainActor
@Suite
struct ConnectionModelSessionChangesTests {
    // MARK: - Subscription

    // No session is open: the first load of a list starts the follow.
    @Test func theModelSubscribesToTheChangesAfterTheCursorOfTheEndpoint() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()
        try await connected.waitForSubscriptions()

        let request = try #require(connected.endpoint.subscribeRequests.elements.first)
        let cursorRequest = try #require(connected.endpoint.executeRequests.elements.first)
        #expect(cursorRequest.query == "query { sessions { cursor } }")
        #expect(
            request.query == "subscription($after: String) { sessionsChanged(after: $after) { added changed removed } }")
        #expect(request.sessionId == nil)
        #expect(request.variables == .object(["after": .string(SessionsEndpointStub.cursor)]))
    }

    @Test func aTrashListAloneAlsoFollowsTheChanges() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshTrashedSessions()

        try await connected.waitForSubscriptions()
    }

    @Test func aModelThatHoldsNoListDoesNotFollowTheChanges() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }

        connected.model.followSessionChanges()

        #expect(connected.model.sessionChangesFollow == nil)
    }

    @Test func anAgentWithNoTrashIsNotFollowed() async throws {
        let connected = try await SessionChangeFixtures.connect(advertisesTrash: false)
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()

        #expect(connected.model.sessionChangesFollow == nil)
    }

    @Test func anAgentWithNoSessionsGroupGetsNoSubscription() async throws {
        let connected = try await SessionChangeFixtures.connect(listsGroup: false)
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()
        try await connected.waitForTheEndOfTheFollow()

        #expect(connected.endpoint.executeRequests.elements.isEmpty)
        #expect(connected.endpoint.subscribeRequests.elements.isEmpty)
    }

    // The gate holds the answer of the cursor query, so the trash comes after
    // the first load of the list and before the subscription. Only the load of
    // the follow can show it.
    @Test func theListsCatchUpWhenTheFollowStarts() async throws {
        let gate = UpdateGate()
        let connected = try await SessionChangeFixtures.connect(cursorGate: gate)
        defer { await connected.model.disconnectAtEnd() }
        try await connected.model.refreshSessions()
        try await connected.waitForLists { !connected.endpoint.executeRequests.elements.isEmpty }
        try connected.store.trashBehindTheClient(SessionChangeFixtures.liveId)

        gate.open()
        try await connected.waitForSubscriptions()

        #expect(connected.model.sessions.map(\.sessionId) == [SessionChangeFixtures.otherLiveId])
    }

    // MARK: - Changes made elsewhere

    @Test func aSessionThatAnotherClientTrashesMovesToTheTrashList() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()

        try connected.store.trashBehindTheClient(SessionChangeFixtures.liveId)
        try await connected.endpoint.sendChange(of: SessionChangeFixtures.liveId)

        try await connected.waitForLists {
            connected.model.trashedSessions.map(\.id).first == SessionChangeFixtures.liveId
                && connected.model.sessions.map(\.sessionId) == [SessionChangeFixtures.otherLiveId]
        }
    }

    @Test func aSessionThatAnotherClientPutsBackMovesToTheSessionList() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()

        try connected.store.putBackBehindTheClient(SessionChangeFixtures.trashedId)
        try await connected.endpoint.sendChange(of: SessionChangeFixtures.trashedId)

        try await connected.waitForLists {
            connected.model.sessions.map(\.sessionId) == [SessionChangeFixtures.trashedId]
                && connected.model.trashedSessions.map(\.id) == [SessionChangeFixtures.otherTrashedId]
        }
    }

    @Test func aSessionThatAnotherClientDeletesLeavesTheTrashList() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()

        try connected.store.emptyBehindTheClient([SessionChangeFixtures.trashedId])
        try await connected.endpoint.sendChange(of: SessionChangeFixtures.trashedId)

        try await connected.waitForLists {
            connected.model.trashedSessions.map(\.id) == [SessionChangeFixtures.otherTrashedId]
        }
    }

    @Test func aRenameOfAnotherClientGivesTheListedSessionItsNewTitle() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()

        connected.store.renameBehindTheClient(SessionChangeFixtures.liveId, to: SessionChangeFixtures.newTitle)
        try await connected.endpoint.sendChange(of: SessionChangeFixtures.liveId)

        try await connected.waitForLists {
            connected.model.sessions.first?.title == SessionChangeFixtures.newTitle
        }
    }

    // MARK: - Loads that overlap

    @Test func aTrashCallDuringALoadOfAChangeKeepsThePagesOfTheList() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        try await connected.model.loadMoreSessions()
        let gate = UpdateGate()
        connected.store.holdList(of: .exclude, at: gate)
        let requestCount = connected.store.listRequests.count
        try await connected.endpoint.sendChange(of: SessionChangeFixtures.liveId)
        try await connected.waitForLists { connected.store.listRequests.count > requestCount }

        let putBack = Task { try await connected.model.putBackSession(SessionChangeFixtures.trashedId) }
        // The call removes the session from the Trash list in the same step
        // in which it starts its load of the lists.
        try await connected.waitForLists {
            !connected.model.trashedSessions.map(\.id).contains(SessionChangeFixtures.trashedId)
        }
        gate.open()
        try await putBack.value

        #expect(connected.model.sessions.count == SessionChangeFixtures.twoPages)
    }

    @Test func theChangesThatComeWhileTheReaderIsBusyGiveOneSignal() async throws {
        let (changes, source) = AsyncThrowingStream<JSONValue, any Error>.makeStream()
        source.yield(.null)
        source.yield(.null)
        source.yield(.null)
        source.finish()
        let signals = SessionChangeSignals(of: changes)
        await signals.relay.value

        var signalCount = 0
        for try await _ in signals.stream {
            signalCount += 1
        }

        #expect(signalCount == 1)
    }

    // MARK: - End of the follow

    @Test func theNextLoadFollowsAgainAfterTheAgentEndsTheSubscription() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        try await connected.endpoint.endSubscription()
        try await connected.waitForTheEndOfTheFollow()

        try await connected.model.refreshSessions()

        try await connected.waitForSubscriptions(2)
    }

    @Test func aNewSessionFollowsAgainAfterTheAgentEndsTheSubscription() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        try await connected.endpoint.endSubscription()
        try await connected.waitForTheEndOfTheFollow()
        try connected.store.trashBehindTheClient(SessionChangeFixtures.liveId)

        _ = try await connected.model.newSession(NewSessionRequest(cwd: SessionChangeFixtures.workingDirectory))
        try await connected.waitForSubscriptions(2)

        #expect(connected.model.sessions.map(\.sessionId) == [SessionChangeFixtures.otherLiveId])
    }

    @Test func aResumedSessionFollowsAgainAfterTheAgentEndsTheSubscription() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        try await connected.endpoint.endSubscription()
        try await connected.waitForTheEndOfTheFollow()

        _ = try await connected.model.resumeSession(
            ResumeSessionRequest(
                cwd: SessionChangeFixtures.workingDirectory, sessionId: SessionChangeFixtures.liveId))

        try await connected.waitForSubscriptions(2)
    }

    @Test func aCursorQueryThatTheAgentAnswersWithAnErrorEndsTheFollowAndLoadsNoList() async throws {
        let connected = try await SessionChangeFixtures.connect(cursorErrorCode: "INTERNAL_ERROR")
        defer { await connected.model.disconnectAtEnd() }

        try await connected.model.refreshSessions()
        try await connected.waitForTheEndOfTheFollow()

        #expect(connected.endpoint.subscribeRequests.elements.isEmpty)
        // The one load of the list is the load of `refreshSessions()`.
        #expect(connected.store.listRequests.count == 1)
    }

    @Test func aRefusedSubscriptionEndsTheFollowAndLoadsNoList() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        let requestCount = connected.store.listRequests.count

        try await connected.endpoint.refuseSubscription(code: "RESYNC_REQUIRED")
        try await connected.waitForTheEndOfTheFollow()

        #expect(connected.store.listRequests.count == requestCount)
        #expect(connected.endpoint.subscribeRequests.elements.count == 1)
    }

    @Test func aNewConnectionStopsTheFollow() async throws {
        let connected = try await SessionChangeFixtures.connect()
        defer { await connected.model.disconnectAtEnd() }
        try await connected.loadAndFollow()
        let (clientEnd, _) = InMemoryTransport.pair()

        _ = await connected.model.connect(over: clientEnd, requestTimeLimit: inProcessRequestTimeLimit)

        #expect(connected.model.sessionChangesFollow == nil)
    }
}
