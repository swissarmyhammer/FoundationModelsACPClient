---
assignees:
- claude-code
position_column: todo
position_ordinal: '8380'
title: Two stream termination handlers do work on another task (deadlock shape of note 96)
---
`Task.cancel()` holds the lock of the cancelled task while `onTermination` runs. A handler that resumes or cancels another task there can deadlock with a second close (found in ACP, fixed in ACP 756516b2). A search of `Sources` found five handlers; two have the shape. No cycle through either one is known.

1. `AgentProcess.swift`, `continuation.onTermination = { _ in state.terminateCurrent() }`: it takes a lock, kills and reaps the child, and `exitLatch.record` resumes each task that waits for the exit.
2. `GraphQL/SAHGraphQLEndpoint.swift`, `continuation.onTermination = { _ in forward.cancel() }`: it cancels another task in the handler.

The other three are safe: `ConnectionGraphQLBackend` and `KeyedWaiters` start a new task, and `AgentExitStatus.wait` resumes only its own waiter.

Fix: the handler gives the work to a new task. The model tests are the three of ACP main 756516b2.

## Acceptance Criteria
- [ ] Neither handler resumes or cancels another task on the thread of the cancel.
- [ ] A deterministic test for each proves it, with no wait on a clock.
- [ ] The agent process is still ended after the consumer stops the stream.