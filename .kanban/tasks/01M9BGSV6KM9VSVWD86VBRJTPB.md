---
comments:
- actor: claude-code
  id: 01m9gvt92ph291hz52kt0nzjr5
  text: |-
    ### Finding (read-only: ACPAgent origin/main ed2858e1 and watcher/one 0840ebda, Multitool origin/main 3bd23674)
    - No dedicated notification. The agent sends no `_sah/session/*` notification, and `session_info_update` goes out only at session/new and resume. `SAH.Trash` of FoundationModelsACP has only the three requests; the wire has no session-change type.
    - A generic one exists: the `sessions` GraphQL endpoint (Multitool `SessionsGraphChanges.swift`) has `subscription { changes(after:) { cursor added changed removed } }`. It reads the Router directory events: trashed, putBack, factsChanged (rename) -> `changed`; deleted -> `removed`; started -> `added`. The tunnel delivers it as `_sah/graphql/next`. `query { session(id:) { title trashedAt } }` and `query { cursor }` give the facts.
    - Limit: `sessions` is a session-tool endpoint (server scope), not one of `agentGraphQLEndpoints`. With no sessionId the tunnel serves it only while the agent has at least one live session; else UNKNOWN_ENDPOINT. A running subscription stays after that session closes.
    - Plan: the client follows this feed (no new wire shape).
  timestamp: 2026-12-10T20:55:15.286759+00:00
- actor: claude-code
  id: 01m9gxjgvgzc3czzkvgcs2bpqj
  text: |-
    ### implement — changed
    - evidence: `/tmp/sah-build-remote swift test --force-resolved-versions` -> 1050 tests in 83 suites passed (after it, one doc comment edit only). New: Sources/FoundationModelsACPClient/Model/ConnectionModel+SessionChanges.swift, .../Model/SessionChangeSignals.swift, Tests/FoundationModelsACPClientTests/Model/ConnectionModelSessionChangesTests.swift (16 tests), .../SessionsEndpointStub.swift. Changed: ConnectionModel.swift, ConnectionModel+List/+Sessions/+Trash.swift, HeldSessionLists.swift, TrashStubAgent.swift, ARCHITECTURE.md. Not committed.
    - how: the model follows `sessions` `subscription { changes }` over the GraphQL tunnel; on a change it loads the held lists again with `session/list` (covers trashed, put back, deleted, renamed, and new). It reads the cursor, reloads, then subscribes after the cursor, so no gap. Changes that come during a load collapse into one load. Held-list loads now run one at a time (an overlapping load shortened the paged list).
    - limit: the agent serves `sessions` only while it has a live session, so a client does not follow before that. Follow-up ^18enm2r holds the text for the agent owner.
    - not verified: tested against an in-process stub agent that serves the `sessions` endpoint as read from Multitool 3bd23674, not against the real FoundationModelsACPAgent (the test target does not depend on it). A change made by a different agent process was not checked.
    - next: /review
  timestamp: 2026-12-10T21:25:58.256985+00:00
- actor: claude-code
  id: 01m9gxr01wwda27xfhakq0wcwn
  text: |-
    ### test — green
    - evidence: `/tmp/sah-build-remote swift test --force-resolved-versions` (one full run, uncommitted working tree) — exit 0; 1050 tests in 83 suites passed, 0 failed, 0 skipped; only warning is the documented mlx "missing creator for mutated node" one. ConnectionModelSessionChangesTests passed. IntegrationTests package not run. No code changed by this step.
    - log: /private/tmp/claude-501/-Users-wballard-github-swissarmyhammer-FoundationModelsACPClient/d06225bc-ab9a-4bf7-8a8d-951ae63a2140/scratchpad/vbrjtpb-test.log
    - next: review
  timestamp: 2026-12-10T21:28:57.660175+00:00
position_column: doing
position_ordinal: '80'
title: The session lists follow Trash changes made elsewhere
---
Found by the review of AgentViewKit lane F (01c607ea, 2026-12-08): ConnectionModel+Trash updates the session list and the Trash list only after calls made through this ConnectionModel (trashSession, putBack, emptyTrash). If another client, another window with its own connection, or the agent itself trashes, puts back or deletes a session, both lists stay stale until the next refresh. Find out whether FoundationModelsACPAgent (main 082c20b0) sends a notification for a session Trash change (Router events .trashed/.putBack/.deleted; a session/update or an _sah notification); if it does, handle it in the model (remove from / add to the lists, take the new name on a rename); if it does not, ask foundationmodelsacpagent-76 for one (an _sah notification with the session id and the change). Tests with the in-process agent pairing. #bug