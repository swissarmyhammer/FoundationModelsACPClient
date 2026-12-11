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
position_column: todo
position_ordinal: '8280'
title: The session lists follow changes when the agent has no live session
---
Found in ^vbrjtpb. The model follows session changes through `subscription { changes }` of the `sessions` GraphQL endpoint. FoundationModelsACPAgent (origin/main ed2858e1) serves that endpoint only as an endpoint of a session's `sessions` tool: it is not in `agentGraphQLEndpoints` (GraphQLTunnel.swift), so a call with no sessionId gets it only while the agent has at least one live session. A client that only shows the session list and the Trash, with no live session on the agent, does not follow until a session opens.

Needed from the agent: serve the `sessions` endpoint (name `sessions`, server scope) in `agentGraphQLEndpoints`, so that `_sah/graphql/endpoints`, `_sah/graphql/execute` (`query { cursor }`) and `_sah/graphql/subscribe` (`subscription($after: String) { changes(after: $after) { added changed removed } }`) work with no sessionId before the first session. No new wire type is needed.

Then in this package: check that the follow starts after the first list load with no session open, and update the doc text that states the live-session limit (ConnectionModel.sessions, ConnectionModel+SessionChanges.swift, ARCHITECTURE.md). #bug