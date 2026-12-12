---
assignees:
- claude-code
comments:
- actor: claude-code
  id: 01m9gxk8vm2p6aktdjfeq8s02t
  text: Sent to foundationmodelsacpagent-76 on 2026-12-10. They carded it ("The sessions endpoint is served with no session") and will do it in step 5, as a server-scope group of the one `sah` endpoint, then send the group and field names. Waits for ACPAgent and the release. At that time the client's `sessions` subscription (ConnectionModel+SessionChanges.swift) moves to the composed names.
  timestamp: 2026-12-10T21:26:22.836600+00:00
- actor: claude-code
  id: 01m9jgy2y32x6ngxw2baq1sg0v
  text: |-
    ### finish — stuck
    - evidence: after fetch on 2026-12-11, FoundationModelsACPAgent origin/main `agentGraphQLEndpoints` (GraphQLTunnel.swift:35-36) lists settings, snapshots, models and mcpServers; there is no sessions endpoint. No code changed here.
    - next: waits for ACPAgent and the release. Then move the `sessions` subscription (ConnectionModel+SessionChanges.swift) to the composed names and update the doc text on the live-session limit.
  timestamp: 2026-12-11T12:23:34.595248+00:00
- actor: claude-code
  id: 01m9jzhsfm7hpzmwredfg2jjeq
  text: |-
    ### implement — changed
    - evidence: on the remote Mac, each exit 0. `swift test --force-resolved-versions`: 1051 tests in 84 suites. `swift test --force-resolved-versions --package-path IntegrationTests --no-parallel`: 30 tests in 7 suites, 1 known issue (on purpose, WireTraceReportTests). The only warning is the SwiftPM "missing creator for mutated node" of mlx-swift. 9 files, not committed: ARCHITECTURE.md, ConnectionModel+SessionChanges.swift, ConnectionModel+Sessions.swift, ConnectionModel.swift, ConnectionModelSessionChangesTests.swift, SessionsEndpointStub.swift, TrashStubAgent.swift, AgentBuiltTrait.swift, GraphQLTunnelTests.swift.
    - found: the composed names (`query { sessions { cursor } }`, `subscription ... sessionsChanged`) were already in the client from the step 5 merge. They match the agent at d180b2b5 (TunnelSessionsTests states the same two documents). The client still held the workaround for the live-session limit; it is removed: the `STORE_NOT_BOUND` branches, `agentDidOpenSession`, `openedSessionCount` and the retry of the cursor query. One result: a session that opens no longer restarts a follow that ended; the next load of a list restarts it.
    - proof: new integration test `theSessionListsFollowChangesWithNoSessionOpen` (one server process stores a session, a second one that opens no session gets a trash and a restore through the group `sessions`). It passed on the client code before the removal. With the old feed name `changes` put into the subscription it failed at its time limit. No unit test could be red first: the behavior with no session comes from the agent.
    - for the next agent: `session/list` gives only a session that had a prompt, so a stored session of a test needs one turn.
    - next: /review. The card stays in doing.
  timestamp: 2026-12-11T16:39:00.340752+00:00
- actor: claude-code
  id: 01m9kmgbm8nn02xwq3snpvtm8p
  text: |-
    Review follow-up on b3e1d6b (coordinator message), done in the working tree, not committed.

    (1) Regression fixed, test-first. Opening a session restarts an ended follow: ConnectionModel.openSession(sending:over:) (used by newSession and forkSession) and resumeInTurn (resumeSession of a session that is not open) now call followSessionChanges() after register. Only that recovery; no live-session limit logic, no STORE_NOT_BOUND. Tests added in ConnectionModelSessionChangesTests: aNewSessionFollowsAgainAfterTheAgentEndsTheSubscription and aResumedSessionFollowsAgainAfterTheAgentEndsTheSubscription. RED seen before the code: both failed ("wait ended on its failure event"). Docs say exactly when an ended follow starts again: ARCHITECTURE.md (new bullet), ConnectionModel.sessions doc, followSessionChanges doc, refreshSessions and refreshTrashedSessions docs, and the file header of ConnectionModel+SessionChanges.swift. List: refreshSessions(cwd:), refreshTrashedSessions(cwd:), newSession, forkSession, resumeSession of a session not open, each after success. loadMoreSessions does not restart it.

    (2) Error answer test. SessionsEndpointStub takes cursorErrorCode and answers the cursor query with a coded error and no data. Test aCursorQueryThatTheAgentAnswersWithAnErrorEndsTheFollowAndLoadsNoList asserts the follow ends, subscribeRequests is empty, and the list is loaded once (the one load of refreshSessions). Mutation check: with newestChangeCursor returning "" instead of throwing noCursor, the test does not pass (a subscribe happens, the follow never ends, the wait hangs; waitUntil has no timeout, so the failure shows as a hang; I killed the run). Source restored from a saved copy; the diff of ConnectionModel+SessionChanges.swift holds only comments. Note for the next agent: pkill of the local sah-build-remote leaves the remote swift-test running and makes the next run refuse ("another remote run of THIS folder"); kill it on the runner host.

    Agent source at d180b2b5 (git show, FoundationModelsACPAgent): the sessions group is served with no session. Sources/FoundationModelsACPAgent/Agent/StartCompositionCall.swift, extension RoutedACPAgent, property agentGraphQLGroups: [settingsEndpoint, modelsEndpoint, snapshotsEndpoint, mcpServersEndpoint, sessionsEndpoint].catalogGroup, doc "The groups of the agent itself, with the server scope ... sessions. The agent holds one endpoint of each for all its sessions, and a call reaches them with or without a session." Same file, header doc: "A call with NO session reaches the groups of the agent itself and each server-scope group of a live session"; executeOnStartComposition builds CallGroups from callGroups(of: call.sessionId) with a nil session id. Sources/FoundationModelsACPAgent/Agent/StartComposition.swift: libraryGroups(toolMode:) lists SessionsGraph.schemaOnlyGroup(); a group the call does not bind keeps its schema-only endpoint (STORE_NOT_BOUND), but sessionsEndpoint is bound in agentGraphQLGroups, so it is not that case. SESSION_REQUIRED is only for session-folder groups (GraphQLTunnelError, SessionToolFactory), and sessions is a server-scope group.

    Runs (remote, sah-build-remote): root swift test: 1054 tests in 84 suites passed, exit 0 (was 1051; +3 new). Integration (--package-path IntegrationTests): 30 tests in 7 suites passed, exit 0, 1 known issue (WireTraceReportTests.aViolationRecordsTheOrderedTraceInTheIssue, deliberate, also in earlier runs).

    ### implement — changed
    - evidence: 10 files — ARCHITECTURE.md, Sources/FoundationModelsACPClient/Model/{ConnectionModel.swift, ConnectionModel+List.swift, ConnectionModel+SessionChanges.swift, ConnectionModel+Sessions.swift, ConnectionModel+Trash.swift}, Tests/FoundationModelsACPClientTests/{SessionsEndpointStub.swift, Model/ConnectionModelSessionChangesTests.swift}, plus the kanban files of this card. Root 1054 passed, integration 30 passed. Not committed, not pushed.
    - next: review, then commit
  timestamp: 2026-12-11T22:45:13.480579+00:00
- actor: claude-code
  id: 01m9n6bc8af5f381fyjgss3gba
  text: |-
    ### finish iteration — closed by reading review (coordinator instruction: no sah review op)
    - implement: changed — follow restarts at refresh/new/resume; docs (ConnectionModel.sessions, +SessionChanges, ARCHITECTURE.md) updated; LiveAgentServer on ACPAgent 7fc77ca7
    - test: green — swift test, 1054 passed (1038 after the later identity/child-refusal removal, b01a7d9)
    - commit: bdec3aa (pushed to main)
    - review: clean by READING the diff (no sah review op; a sub-agent review was inconclusive when its server dropped)
    - not verified: an end-to-end run against the real agent with no live session (IntegrationTests were not run; package update timed out). The agent side is the ACPAgent group factories; no field was needed from ACPAgent.
  timestamp: 2026-12-12T13:16:19.082421+00:00
position_column: done
position_ordinal: ffc980
title: The session lists follow changes when the agent has no live session
---
Found in ^vbrjtpb. The model follows session changes through `subscription { changes }` of the `sessions` GraphQL endpoint. FoundationModelsACPAgent (origin/main ed2858e1) serves that endpoint only as an endpoint of a session's `sessions` tool: it is not in `agentGraphQLEndpoints` (GraphQLTunnel.swift), so a call with no sessionId gets it only while the agent has at least one live session. A client that only shows the session list and the Trash, with no live session on the agent, does not follow until a session opens.

Needed from the agent: serve the `sessions` endpoint (name `sessions`, server scope) in `agentGraphQLEndpoints`, so that `_sah/graphql/endpoints`, `_sah/graphql/execute` (`query { cursor }`) and `_sah/graphql/subscribe` (`subscription($after: String) { changes(after: $after) { added changed removed } }`) work with no sessionId before the first session. No new wire type is needed.

Then in this package: check that the follow starts after the first list load with no session open, and update the doc text that states the live-session limit (ConnectionModel.sessions, ConnectionModel+SessionChanges.swift, ARCHITECTURE.md). #bug