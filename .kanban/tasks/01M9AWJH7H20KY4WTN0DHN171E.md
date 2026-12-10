---
comments:
- actor: claude-code
  id: 01m9gvp9zv954bmw5gthd30cqe
  text: 'Waits for the release; nothing to do on main. Superseded in shape: FoundationModelsACP step 5 removed `Endpoint.form` and `scope` altogether. The client side is done on branch step5-one-endpoint (5a24c3e and later, head 16df467), which merges to main at the release. Close this card with that merge.'
  timestamp: 2026-12-10T20:53:05.147872+00:00
position_column: todo
position_ordinal: '8180'
title: 'Pin FoundationModelsACP one endpoint: ConnectionGraphQLBackend reads Endpoint.form'
---
At the pin move to the FoundationModelsACP commit of card 06mh1cz (branch one-endpoint-sah): ConnectionGraphQLBackend.swift:242 (clientScopes[endpoint.scope]) and :246 (endpoint.scope.rawValue) do not compile, because Endpoint.scope is now Scope?. Switch on Endpoint.form: .scoped(scope) as today; .grouped(groups) = the one endpoint sah (use it when the client learns the groups form; until then leave it out with a log line); .invalid = leave out and log. Moves together with ACPAgent TS4 and the app (step 5); the agent lists sah only after this pin. #feature