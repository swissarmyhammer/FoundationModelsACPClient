---
comments:
- actor: claude-code
  id: 01m9gvp9zv954bmw5gthd30cqe
  text: 'Waits for the release; nothing to do on main. Superseded in shape: FoundationModelsACP step 5 removed `Endpoint.form` and `scope` altogether. The client side is done on branch step5-one-endpoint (5a24c3e and later, head 16df467), which merges to main at the release. Close this card with that merge.'
  timestamp: 2026-12-10T20:53:05.147872+00:00
- actor: claude-code
  id: 01m9jgy485pcb16s7tzm4nvzds
  text: |-
    ### finish — stuck
    - evidence: after fetch on 2026-12-11, FoundationModelsACP origin/main does not have the step5-one-endpoint commits (head 41e6692); `SAH.GraphQL.Endpoint` there still has `var scope: Scope`. The client work is on origin/step5-one-endpoint (b35f905), which does not have the last 3 commits of main (decf506, 402d901, ad993b6). No code changed here.
    - next: at the release, merge main into step5-one-endpoint, merge that branch to main, and close this card. A person decides when the release is.
  timestamp: 2026-12-11T12:23:35.941826+00:00
- actor: claude-code
  id: 01m9jhzv1szwm3bzbaszsayha9
  text: |-
    ### finish — clean
    - evidence: step 5 is on main as 655e96a (merge of ad993b6 into step5-one-endpoint), ACP e50b3c7f. 1054 tests in 84 suites pass; IntegrationTests builds. A read-only review of the merge and of this card passed with no findings (the sah review op is off by shared note 95).
    - next: IntegrationTests/LiveAgentServer does not build until FoundationModelsACPAgent adapts: 00e861e3 uses MarketplacesTool, which the step 5 Marketplaces pin does not have. Then move that pin.
  timestamp: 2026-12-11T12:42:00.633962+00:00
position_column: done
position_ordinal: ffc780
title: 'Pin FoundationModelsACP one endpoint: ConnectionGraphQLBackend reads Endpoint.form'
---
At the pin move to the FoundationModelsACP commit of card 06mh1cz (branch one-endpoint-sah): ConnectionGraphQLBackend.swift:242 (clientScopes[endpoint.scope]) and :246 (endpoint.scope.rawValue) do not compile, because Endpoint.scope is now Scope?. Switch on Endpoint.form: .scoped(scope) as today; .grouped(groups) = the one endpoint sah (use it when the client learns the groups form; until then leave it out with a log line); .invalid = leave out and log. Moves together with ACPAgent TS4 and the app (step 5); the agent lists sah only after this pin. #feature