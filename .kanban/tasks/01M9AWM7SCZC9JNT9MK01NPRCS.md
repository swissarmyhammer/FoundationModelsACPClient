---
comments:
- actor: wballard
  id: 01m9az9qqnsgw9pcaawq5abmdj
  text: 'Done 2026-12-08: main aa4d544 (e8310fc + aa4d544). The test of trust .external is removed; a new test proves the agent''s viewer decides the writer through the tunnel. Reviewed; 1019 tests pass. Extras told ''no use left''.'
  timestamp: 2026-12-08T14:00:40.949510+00:00
position_column: done
position_ordinal: ffc380
title: 'The external client concept goes: remove the test of trust .external'
---
User decision 2026-12-08 (through the coordinator): the external client concept goes; a valid token has full access. GraphQLViewer.Trust (userDevice/external) and EXTERNAL_CLIENT_* go; Extras removes the type last (its step B). Extras A0 is on main 25d493e. The one use here: SAHGraphQLEndpointTests.anExternalConnectionGetsUnreachableBoardForADifferentBoard. Remove it (worktree FoundationModelsACPClient-no-external, branch no-external-client), run the suite, review, push, and tell foundationmodelsextras-4c 'no use left'. AgentViewKit and FoundationModelsACP have no use. #cleanup