---
assignees:
- claude-code
position_column: done
position_ordinal: ffc680
title: Two stream termination handlers do work on another task (deadlock shape of note 96)
---
`Task.cancel()` holds the lock of the cancelled task while `onTermination` runs. A handler that resumes or cancels another task there can deadlock with a second close (found in ACP, fixed in ACP 756516b2). A search of `Sources` found five handlers; two have the shape. No cycle through either one is known.

1. `AgentProcess.swift`, `continuation.onTermination = { _ in state.terminateCurrent() }`: it takes a lock, kills and reaps the child, and `exitLatch.record` resumes each task that waits for the exit.
2. `GraphQL/SAHGraphQLEndpoint.swift`, `continuation.onTermination = { _ in forward.cancel() }`: it cancels another task in the handler.

The other three are safe: `ConnectionGraphQLBackend` and `KeyedWaiters` start a new task, and `AgentExitStatus.wait` resumes only its own waiter.

Fix: both handlers give the work to `runAfterCancel` (`AfterCancel.swift`), which runs it on a dispatch queue, not a Swift task, because the reap blocks its thread. Tests: `StreamCancelHandlerTests`; both fail without the fix.

## Acceptance Criteria
- [x] Neither handler resumes or cancels another task on the thread of the cancel.
- [x] A deterministic test for each proves it, with no wait on a clock.
- [x] The agent process is still ended after the consumer stops the stream.