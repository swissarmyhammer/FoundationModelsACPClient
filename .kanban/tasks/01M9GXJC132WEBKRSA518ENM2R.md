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
position_column: doing
position_ordinal: '8180'
title: The session lists follow changes when the agent has no live session
---
Found in ^vbrjtpb. The model follows session changes through `subscription { changes }` of the `sessions` GraphQL endpoint. FoundationModelsACPAgent (origin/main ed2858e1) serves that endpoint only as an endpoint of a session's `sessions` tool: it is not in `agentGraphQLEndpoints` (GraphQLTunnel.swift), so a call with no sessionId gets it only while the agent has at least one live session. A client that only shows the session list and the Trash, with no live session on the agent, does not follow until a session opens.

Needed from the agent: serve the `sessions` endpoint (name `sessions`, server scope) in `agentGraphQLEndpoints`, so that `_sah/graphql/endpoints`, `_sah/graphql/execute` (`query { cursor }`) and `_sah/graphql/subscribe` (`subscription($after: String) { changes(after: $after) { added changed removed } }`) work with no sessionId before the first session. No new wire type is needed.

Then in this package: check that the follow starts after the first list load with no session open, and update the doc text that states the live-session limit (ConnectionModel.sessions, ConnectionModel+SessionChanges.swift, ARCHITECTURE.md). #bug