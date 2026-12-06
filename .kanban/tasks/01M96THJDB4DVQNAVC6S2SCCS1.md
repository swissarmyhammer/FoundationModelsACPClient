---
position_column: todo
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