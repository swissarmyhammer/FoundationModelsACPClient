---
comments:
- actor: claude-code
  id: 01m96yqd7vwjrexqtpwvzav1hn
  text: |-
    FoundationModelsACP 1a0aa1c (2026-12-06) makes `SessionEntry.ID.searchHitID` optional. It is nil for `.unidentified(position:)`, `init?(searchHitID:)` refuses `position:<n>`, and `SessionEntry.ID` does not conform to `LosslessStringConvertible` now. The reason: a replay in another order can give the same position to another entry. The id in memory does not change, so the models do not change.

    When this package updates its pin of FoundationModelsACP:

    1. `Tests/FoundationModelsACPClientTests/Model/SessionModelWireEntryTests.swift:131` and `:139` read the text form of each id in `everyKindIDs`, also of the unidentified id. Both tests must unwrap `searchHitID`, and use only the ids that have a wire id. The unidentified id has the text form nil.
    2. The comment at `Sources/FoundationModelsACPClient/Model/SessionModel.swift:476` names the `LosslessStringConvertible` initializer, which is removed. Remove that part of the comment.
    3. `Sources/FoundationModelsACPClient/Model/ConnectionModel.swift` lines 254, 269 and 695 read the buffer limits as `Int`. They are `Int?` now (see the description of this task).
  timestamp: 2026-12-07T00:33:42.651173+00:00
- actor: claude-code
  id: 01m96zrjkgw5xmynfn43txgkht
  text: |-
    FoundationModelsACP cfd3791 (2026-12-06) changes the type of `AccumulatedTerminal.output` from `Data` to `TerminalOutputBytes`. When this package updates its pin:

    1. `Sources/FoundationModelsACPClient/Model/TerminalEntry.swift:63` assigns `terminal.output` to `bytes` (`Data`). Keep the `TerminalOutputBytes` value in the entry, and read a range only when a view needs it. A copy of all bytes into `bytes` would put the output in memory again. `text` can use `AccumulatedTerminal.outputText`, which also tells about lost bytes and a missing file.
    2. The session model makes its engine with no files, so the output stays in memory. To use files, the host gives a folder, and the model makes `SessionMergeEngine(terminalOutputFile:)` with `ToolOutputFile.create(in:named:pathExtension:)` of FoundationModelsExtras. The host removes the folder with the session.
    3. `AccumulatedTerminal.outputFailure` tells that output bytes are lost. `TerminalEntry` does not show it yet.
    4. A replay can give more than one update for a terminal: a `terminal_update` with the first chunk as the output snapshot, the later chunks, then a `terminal_update` with only the exit status.
  timestamp: 2026-12-07T00:51:49.488915+00:00
- actor: claude-code
  id: 01m970ct56fmyhwthrc5exnfwh
  text: |-
    Part of this card is done (2026-12-06), so that `main` builds with FoundationModelsACP cfd3791. The full `swift test` passes.

    Done:
    - `ConnectionModel.swift` and `BoundedIDSet` accept nil as no limit. With the default limits, no pending event is discarded (test with 1025 updates of one session and 65 sessions).
    - `TerminalEntry` has `output` (`TerminalOutputBytes`), which shares its bytes with the engine. `bytes` is now computed from it, and each read makes a copy.
    - The tests of the text form of a wire id, the comment at `entry(forWireID:)`, and the one text with a `SessionEntry.ID` in it (`SessionModel.changeEntry`).

    Not done:
    - `closedSessionLimit` (1024) has no named source.
    - The examination of the test in `ConnectionModelSessionTests.swift` that uses both streams. It passes with no change.
    - `TerminalEntry` does not show `undecodableOutputCount` or `outputFailure`.
    - The engine of the session model keeps the output in memory. It does not use `SessionMergeEngine(terminalOutputFile:)` yet.
  timestamp: 2026-12-07T01:02:52.582705+00:00
- actor: claude-code
  id: 01m9grg3whmn9xmacqap5wkzyx
  text: |-
    Research at head f10a4d1 (ACP b0f1bda). All four "not done" items of the last comment are still open in the code:

    1. `ConnectionModel.closedSessionLimit = 1024` has no source. It bounds `closedSessionIds` and `sessionsWithMissedEvents`. Plan: remove it, both become plain sets (the router of ACP keeps its missed marks with no limit too).
    2. The test `aResumeAfterACancelledStartedResumeEndsItsReplayOnlyAtItsOwnMarker` is not honest: `session.attach(heldSubscription(...))` adds a SECOND feed. The connection consumer (`subscribeToAllSessions`) still feeds the model at once, so nothing is held. Plan: hold the consumer with `beforeApplyingEvent`.
    3. `TerminalEntry` shows neither `undecodableOutputCount` nor `outputFailure`.
    4. The engine of `SessionModel` is `SessionMergeEngine()`. Plan: the host gives a folder for each session.

    Also found (comment 2, item 4): `SessionModel.changeInPlace(to:)` indexes `transcriptUpdates[entryIndex]`. A terminal of more than one chunk gives more than one update, so the indexes shift and a share update rebuilds the whole transcript.
  timestamp: 2026-12-10T19:57:16.561096+00:00
- actor: claude-code
  id: 01m9gtmvph6wb27f0s574kfxxd
  text: |-
    ### implement — changed
    - evidence: `/tmp/sah-build-remote swift test --force-resolved-versions` exit 0, 1032 tests in 82 suites passed, only the known warning (mlx-swift_Cmlx.bundle). Not committed.
    - done: (1) `closedSessionLimit` (1024) is removed; the closed sessions and the missed sessions are plain sets with no limit. (2) The cancelled-resume test fed the model twice (the connection consumer plus a held per-session stream); it now holds the one real consumer with `beforeApplyingEvent`. With `ReplayRequests.didFinish` temporarily broken it fails. `heldSubscription` is removed. (3) `TerminalEntry` has `outputFailure` and `undecodableOutputCount`. (4) `ConnectionModel.init` takes `terminalOutputFolder`; each session model keeps terminal output in files of its folder (`ToolOutputFile`). (5) `SessionModel.replace(with:)` applied `transcriptUpdates[entryIndex]`, so a terminal of two chunks rebuilt the whole transcript; fixed.
    - public API: new `ConnectionModel.init` parameter `terminalOutputFolder: (@Sendable (SessionId) -> URL)? = nil`; new `TerminalEntry.outputFailure` and `TerminalEntry.undecodableOutputCount`; `TerminalEntry.bytes` now throws (before: empty data on a read failure); `TerminalEntry.text` is now `AccumulatedTerminal.outputText`, with a line in brackets for lost bytes or a missing file.
    - note for review: the older tests of `replace(with:)` compare `ObjectIdentifier`s of objects that can already be freed, so a rebuild can pass them. The new test holds the old entries. The older tests are not changed.
    - next: /review
  timestamp: 2026-12-10T20:34:49.169604+00:00
- actor: claude-code
  id: 01m9gtx8m0d43s38k9aek2rfz5
  text: |-
    ### test — green
    - evidence: `/tmp/sah-build-remote swift test --force-resolved-versions` (one full run, working tree uncommitted) exit 0; Swift Testing: 1032 tests in 82 suites passed, 0 failed, 0 skipped (XCTest: 0 tests); the only warning is the documented "missing creator for mutated node ... mlx-swift_Cmlx.bundle". No .swift-format file in the repo, so `swift format lint` was not run. IntegrationTests package was not run. No code changes made by this step.
    - log: /private/tmp/claude-501/-Users-wballard-github-swissarmyhammer-FoundationModelsACPClient/d06225bc-ab9a-4bf7-8a8d-951ae63a2140/scratchpad/s2sccs1-test-full.log
    - next: review
  timestamp: 2026-12-10T20:39:24.544393+00:00
position_column: doing
position_ordinal: '80'
title: Optional SessionUpdateBufferLimits of FoundationModelsACP, and the limits of the pending events
---
## Why

FoundationModelsACP 8ad82ee (2026-12-06) changes `SessionUpdateBufferLimits`: `maximumUpdatesPerSession` and `maximumSessions` are `Int?`, and `nil` (no limit) is the default. Rule of the user (2026-12-06): no limit, size, count or timeout without a named source. This package pins FoundationModelsACP fb08304, so its build breaks only when it updates that pin.

## What

- `Sources/FoundationModelsACPClient/Model/ConnectionModel.swift` reads the two values as `Int` at line 254 (`SessionUpdateBufferLimits.default.maximumSessions`), line 269 (`BoundedIDSet(limit: pendingLimits.maximumSessions)`) and line 695 (`count > pendingLimits.maximumUpdatesPerSession`). These lines must accept `nil` as no limit.
- `ConnectionModel` has its own buffer of pending events for a session with no model yet (`pendingEvents`, `pendingOrder`, `keepPending(_:of:)`). It uses the same limits, and it discards all pending events of a session at the limit. With `nil` it must discard nothing.
- Do not replace a limit with another number.

## Also new in FoundationModelsACP

- The router keeps an event only while no subscriber got it. This package reads only `subscribeToAllSessions()`. A later first `subscribe(to:)` gets `hasMissedUpdates` and not the old events. The test at `ConnectionModelSessionTests.swift:767` uses both streams: examine it.
- `AccumulatedTerminal.undecodableOutputCount` tells that the output of a terminal is not complete. `TerminalEntry` does not show it yet.

## Tests

- With the default limits, each pending event of a session gets to its model, also for more than 1024 events and more than 64 sessions.
- With a limit that the host gives, the model gets `hasMissedUpdates`, as today.