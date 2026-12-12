# Architecture

## No backward compatibility

This package has not shipped, and none of the swissarmyhammer packages has. We do not keep backward compatibility, and we do not write code for it.

- When a file format or an on-disk layout changes, write and read only the new one. Do not keep a reader for the old format, and do not write migration code. Data on disk in the old format may simply stop working.
- When an API changes, change every caller in the same change, or in the packages that depend on it. Do not keep deprecated aliases, shims, or old overloads.
- Do not keep a schema version only so that an old file can still be read.

This rule holds until we ship. When we ship, this section will say what we promise from then on.

## The session Trash

`ConnectionModel` holds two lists of sessions: `sessions`, the live sessions, and `trashedSessions`, the sessions in the Trash of the agent (the SAH extension `SAH.Trash` of FoundationModelsACP).

- `sessions` loads one page at a time (`refreshSessions(cwd:)`, `loadMoreSessions()`). It sends no Trash filter, so it holds no trashed session.
- `trashedSessions` loads each page in one call (`refreshTrashedSessions(cwd:)`). A Trash view shows the whole Trash, and Empty Trash acts on the whole Trash. Thus the model does not page the Trash list.
- `trashSession(_:)`, `putBackSession(_:)`, `emptyTrash(_:)`, and `deleteSession(_:)` on an agent with the Trash change the lists at once, and then load again each list that the model holds. A failure of such a load is logged, and does not make the call fail, because the agent already did the work.
- A change that the model did not make (another client, or the agent itself) comes from the feed `sessionsChanged` of the group `sessions` of the GraphQL endpoint `sah` of the agent, through the SAH GraphQL tunnel. ACP and the SAH extensions have no notification of their own for it. The model reads only the cursor of the group and the fact that a change came, and then loads the held lists again with `session/list`. The model follows only when the endpoint list has the group. The group needs no session: the agent holds its endpoint and answers a call with no session id, so the model starts the follow after each load of a list.
- The follow ends when the agent ends its subscription (for example with `RESYNC_REQUIRED`), when a call of the follow fails, and when the connection closes. The model does not tell a host that it ended. An ended follow starts again, and loads the held lists again, only after a successful `refreshSessions(cwd:)`, `refreshTrashedSessions(cwd:)`, `newSession(_:)`, `forkSession(_:cut:)`, or `resumeSession(_:)` of a session that is not open. `loadMoreSessions()` does not start it again.
- The loads of the held lists run one after the other.
- Only `emptyTrash(_:)` deletes a session for ever.
