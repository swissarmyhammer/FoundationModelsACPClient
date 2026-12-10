---
position_column: todo
position_ordinal: '8180'
title: 'Pin FoundationModelsACP one endpoint: ConnectionGraphQLBackend reads Endpoint.form'
---
At the pin move to the FoundationModelsACP commit of card 06mh1cz (branch one-endpoint-sah): ConnectionGraphQLBackend.swift:242 (clientScopes[endpoint.scope]) and :246 (endpoint.scope.rawValue) do not compile, because Endpoint.scope is now Scope?. Switch on Endpoint.form: .scoped(scope) as today; .grouped(groups) = the one endpoint sah (use it when the client learns the groups form; until then leave it out with a log line); .invalid = leave out and log. Moves together with ACPAgent TS4 and the app (step 5); the agent lists sah only after this pin. #feature