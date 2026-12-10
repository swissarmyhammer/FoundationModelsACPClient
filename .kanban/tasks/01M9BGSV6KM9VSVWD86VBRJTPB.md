---
position_column: todo
position_ordinal: '8280'
title: The session lists follow Trash changes made elsewhere
---
Found by the review of AgentViewKit lane F (01c607ea, 2026-12-08): ConnectionModel+Trash updates the session list and the Trash list only after calls made through this ConnectionModel (trashSession, putBack, emptyTrash). If another client, another window with its own connection, or the agent itself trashes, puts back or deletes a session, both lists stay stale until the next refresh. Find out whether FoundationModelsACPAgent (main 082c20b0) sends a notification for a session Trash change (Router events .trashed/.putBack/.deleted; a session/update or an _sah notification); if it does, handle it in the model (remove from / add to the lists, take the new name on a rename); if it does not, ask foundationmodelsacpagent-76 for one (an _sah notification with the session id and the change). Tests with the in-process agent pairing. #bug