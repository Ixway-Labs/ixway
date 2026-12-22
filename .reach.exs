# Reach architecture policy — `mix reach.check --arch`, run by `mix precommit`.
#
# Only invariants this repo already states in prose belong here. Reach's smell
# and candidate output stays advisory (`mix reach.check --smells`): most of it
# is a review lead, and several of its rules fire on patterns this codebase
# adopts on purpose — documented bare rescues at transport boundaries, `* 1.0`
# where a float return is part of the contract.
#
# `except` names a seam and keeps the rest of the rule sharp. Widening one is
# a decision worth a comment here, not a quiet edit.
[
  # First match wins, so the two composition roots are named before the
  # `Ixway.*` catch-all. Both legitimately reach into the Phoenix layer —
  # `Ixway.Application` starts the endpoint, and the bench rig mounts
  # `IxwayWeb.Plugs.Gateway` directly so it measures the plug rather than the
  # router — and giving each its own layer says that once, here, instead of
  # leaving `core -> web` looking permitted everywhere.
  layers: [
    web: "IxwayWeb.*",
    tasks: "Mix.Tasks.*",
    boot: "Ixway.Application",
    bench: "Ixway.Bench.*",
    # The browser may render pure fictional catalog/rate data, but must not
    # depend on the operator harness that provisions and starts that browser.
    demo_data: ["Ixway.Demo.Catalog", "Ixway.Demo.IllustrativeSpend"],
    # ADR-0256: the isolated demo harness authenticates through the normal
    # controller and starts its loopback endpoint. It is an operator harness,
    # not an application domain dependency.
    demo: ["Ixway.Demo.*", "Ixway.DemoRuntime"],
    # The `self` extraction backend is the third composition root, and the
    # only one that is *runtime* rather than boot or harness: ADR-0030's
    # loopback drives ixway through its own front door, so that a labeling
    # call is authorised, budgeted, priced, and settled by exactly the path a
    # customer's call takes — which is what makes extraction spend visible in
    # the ledger at all (ADR-0009's netting). It reaches `IxwayWeb.Endpoint`
    # for one thing: this node's own listener (through the classifier
    # loopback's `local_listener_url/0`, never the public URL, which a proxy
    # fronts), and only as the fallback when the operator has not pointed
    # `gateway_url` at a relocated port. Named here rather than excepted so
    # `core -> web` keeps meaning "no", and so this seam has to be argued
    # with rather than widened.
    #
    # Widened deliberately, by exactly the mechanism ADR-0030 promised: a new
    # ixway-originated call site gets a new role value on the same loopback,
    # not a new seam. `Self*` covers `Self` and `SelfClassification` (the
    # ladder's escalation rung, `role: classification`), which shares
    # `Self.loopback_url/0` precisely so the Endpoint fallback stays inside
    # this layer. A third occupant should be a third role value; anything
    # else argues here first.
    #
    # Widened again by exactly that mechanism: Ask (ADR-0069) is the third
    # role value, and `Ixway.Ask.Client.Gateway` is its loopback client — it
    # resolves the URL through `Self.loopback_url/0` and owns nothing else the
    # core needs, so `Ixway.Ask.Loop` hands it headers and a body and never
    # reaches this layer itself.
    #
    # Widened a third time, same mechanism again: ADR-0089's
    # classifier judge is the fourth role value (`role: routing`), and
    # `Ixway.Gateway.Routing.Classifier.Client.Loopback` is its client. Unlike
    # the two above it, this one resolves the endpoint URL *itself* rather
    # than sharing `Self.loopback_url/0` — its caller is a routing strategy on
    # the request path, and the request path is forbidden
    # `Ixway.Observe.Extract.*` by a rule below with no excepts. So the
    # `IxwayWeb.Endpoint` call is in this module, and this module is in this
    # layer, which is the same argument the first occupant makes.
    # ADR-0096 adds customer-submitted batch work. Unlike internal inference,
    # it retains the submitting key's identity, not an ixway role; the client
    # resolves only the local endpoint and uses the normal gateway for execution.
    loopback: [
      "Ixway.Observe.Extract.Backend.Self*",
      "Ixway.Ask.Client.Gateway",
      "Ixway.Gateway.Routing.Classifier.Client.Loopback",
      # ADR-0092 reuses the routing role and endpoint through that client.
      # The answer judge is off-path; no request-path exception is added.
      "Ixway.Observe.Routing.Escalation.Client",
      # ADR-0108: the deferred/offline judge uses the same endpoint and role.
      "Ixway.Observe.Routing.Classifier.Client",
      # Explicit synthetic compatibility checks exercise one privately bound
      # model through the same local gateway and settle under their own role.
      # Scoped receipt reads and claim admission stay in core.
      "Ixway.Intelligence.Verification.Client",
      "Ixway.Batches.Client"
    ],
    core: "Ixway.*"
  ],
  deps: [
    forbidden: [
      # The core is the part others run and embed; the Phoenix layer is one
      # way to drive it.
      {:core, :web},
      {:core, :demo},
      {:core, :demo_data},
      {:web, :demo},

      # A Mix task is an operator entry point. Runtime code calling into one
      # would make the task's argument parsing and `Mix.shell/0` output part
      # of the running system.
      {:core, :tasks},
      {:web, :tasks},
      {:bench, :tasks},

      # The bench harness is a measuring instrument, not a component: a
      # `Ixway.Bench.*` call from the core or the web layer would mean the
      # served path had grown a dependency on the thing that measures it.
      {:core, :bench},
      {:web, :bench}
    ]
  ],
  calls: [
    forbidden: [
      # The iron rule: **nothing on the request path touches Postgres.**
      # Auth, budget, routing, and pricing all resolve from ETS warmed at
      # boot, and that is what makes the proxy's added latency a memory read
      # instead of a query. A `Repo` call appearing in any module below is the
      # regression this rule exists to catch.
      #
      # The three exceptions are the warm side of that arrangement, and all
      # say so in their own docs: `Budget.warm/0` and `Budget.recorded_micro/3`
      # rebuild the ETS counters from durable rows at boot and on the
      # reconcile sweep, `RateLimit.warm/0` rebuilds the current UTC minute,
      # and `Gateway.Keys` is the admin CRUD that mints and revokes keys. None
      # is reachable from `IxwayWeb.Plugs.Gateway.call/2`.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         # ADR-0124: explicit typed inference has the same no-SQL rule.
         "IxwayWeb.Plugs.SystemOne",
         "Ixway.SystemOne.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         # Request shaping runs inside the plug, between the routing
         # decision and the upstream call.
         "Ixway.Shape",
         "Ixway.Shape.*",
         # The retrieval channel answers `POST /mcp` from the key ETS and
         # the originals store; it is a request path too.
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.Repo.*", "Ecto.Adapters.SQL.*"],
       except: ["Ixway.Gateway.Budget", "Ixway.Gateway.Keys", "Ixway.Gateway.RateLimit"]},

      # The sibling rule (ADR-0023): **no inference on the request path.**
      # `Nx.Serving` is never called during a proxied request — the trace
      # pipeline calls it asynchronously from Oban workers — until complexity
      # routing makes it a deliberate, measured decision. `Ixway.Intel.*` is
      # in the callee list so the rule survives refactoring: reaching the
      # intel tier from the hot path is the violation, whichever function
      # ends up making the serving call. No excepts; complexity routing
      # argues with this line, it does not widen it.
      # Dynamic complement: IntelIronRuleTest.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         # `Ixway.Observe` itself — deliberately not `Ixway.Observe.*`.
         # `Observe.emit/1` runs *in the request process* before it casts to
         # the pipeline, so it is request path; everything below it is the
         # async trace pipeline, which is exactly where inference belongs.
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ],
       [
         # ADR-0122: typed judges are background work as well. Pure Config
         # and Policy are intentionally outside this execution-only boundary.
         #
         # A callee pattern matches `Module.fun/arity`, so a bare module
         # name matches no call: these entries carry `.*` (corrected with
         # ADR-0287 — the bare `Client`, `Worker`, `Endpoint` and
         # `Ixway.Observe.Tokenizer` entries had enforced nothing).
         # `Ixway.Routing.Intelligence.Client` has its own rule below, for its
         # one sanctioned on-path caller.
         "ReqLLM.evaluate/*",
         "ReqLLM.Evaluation.*",
         "ReqLLM.Providers.TypeSafe.*",
         "Ixway.Routing.Intelligence.Worker.*",
         "Ixway.Routing.Intelligence.Evaluation.*",
         "Nx.Serving",
         "Nx.Serving.*",
         "Bumblebee",
         "Bumblebee.*",
         "Ixway.Intel",
         "Ixway.Intel.*",
         # ADR-0071's local tokenizer is the same hazard wearing a smaller
         # coat: a NIF that reads a whole block, belonging to the derive tier.
         # Named here so "weigh it on the way past" never becomes a hot-path
         # experiment that measures fine on a warm cache and stalls on a cold
         # one.
         "Tokenizers",
         "Tokenizers.*",
         "Ixway.Observe.Tokenizer.*"
       ], except: []},

      # ADR-0287: the one judge call ixway makes while a client waits —
      # Task intent's opt-in blocking first-request `kind` judgment — goes
      # through the same strict client the deferred worker uses, so egress
      # guard, response cap, model pin, credentials and no-retry are not
      # reimplemented. Exactly one caller is excepted, and only from this
      # callee: the rules above and below still forbid `TaskIntent.Judge` a
      # *direct* call to ReqLLM evaluation, the worker, the transport adapter, Nx,
      # the intel tier, the tokenizer or Postgres. Reach does not follow
      # callees, so it does not prove the Judge never reaches them: it does,
      # through `Client`/`Questions`, and reaches Postgres through
      # `Intelligence.BlockingRecord`, which the call's own supervised
      # process runs only after the waiting request has its answer. It runs
      # only on the profile's opt-in plus the install-wide consent
      # `routing.task_intent.on_path` (default off).
      # This is the classifier loopback's argument (ADR-0089) made once
      # more, narrowly; a second on-path judge argues here, it does not
      # join this except.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.Routing.Intelligence.Client.*"],
       except: ["Ixway.Gateway.Routing.TaskIntent.Judge"]},

      # ADR-0031's third sibling: **no extraction on the request path.** The
      # ephemeral tier (ADR-0072) labels from the request's own bytes, which
      # is exactly the shape that tempts somebody to do it where the bytes
      # first appear — in the plug. It fires from
      # `Ixway.Observe.Settlement.prepare/1` instead, a Broadway processor,
      # and the digest build plus the backend call must never be reachable
      # from a proxied request. Same caller list as the two rules above, and
      # the same posture: argue with this line, do not widen it.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Shape",
         "Ixway.Shape.*",
         # `Ixway.Observe` itself, not `Ixway.Observe.*`, for the reason the
         # rule above gives: `emit/1` runs in the request process.
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.Observe.Extract", "Ixway.Observe.Extract.*"], except: []},

      # The org model (`Ixway.Org`) is a dashboard and background reader
      # over Postgres — principals, units, memberships, identity bindings —
      # and resolution happens at read time against the rollup's raw
      # identity, never at settlement and never in the plug. A
      # request-path module reaching it would be the `Repo` rule above with
      # one indirection, so it is named here rather than left to inference.
      # No excepts; the per-key seed runs at boot and on mint, both off path.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Shape",
         "Ixway.Shape.*",
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.Org", "Ixway.Org.*"], except: []},

      # ADR-0068: the query surface plans and executes analytic reads on
      # `Ixway.QueryRepo`, a second pool with server-side bounds. Two rules.
      # First, no request-path module reaches it — the `Repo` rule above with
      # one indirection, and a scan that would sit behind a proxied request.
      # No excepts. Dynamic complement: `Ixway.Query.IronRuleTest`.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Shape",
         "Ixway.Shape.*",
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.QueryRepo", "Ixway.QueryRepo.*", "Ixway.Query", "Ixway.Query.*"], except: []},

      # Second, the query surface never touches the primary: only the
      # read-only repo, so an analytic read can never queue behind — or in
      # front of — a ledger commit or an Oban job. Saved queries are the one
      # primary write the surface needs and live in `Ixway.SavedQueries`,
      # an admin mutation outside this namespace on purpose.
      # `Ecto.Adapters.SQL` stays reachable for `to_sql/3` (the property
      # test and the explorer's "show SQL"); it names the repo it is given.
      # ADR-0151 keeps these direct-call restrictions for analytics while
      # ReadPolicy delegates bounded primary policy reads to Operator.Settings.
      # Query.IronRuleTest checks their exact table, keys and query shape so a
      # lagging analytics replica cannot retain withdrawn disclosure consent.
      {["Ixway.Query", "Ixway.Query.*", "IxwayWeb.ExploreLive", "IxwayWeb.ExploreLive.*"],
       ["Ixway.Repo", "Ixway.Repo.*"], except: []},

      # ADR-0069: Ask is a client of the query surface and nothing else.
      # Two rules, mirroring the query surface's own. No request-path module
      # reaches the loop — it is a dashboard-driven loopback *client* of the
      # gateway, and the plug reaching it would be a request calling itself.
      # ADR-0108 extends this boundary to all internal Lemieux sessions,
      # including tool-free calls. No excepts.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Shape",
         "Ixway.Shape.*",
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ],
       [
         "Ixway.Ask",
         "Ixway.Ask.*",
         "Ixway.AskQuestions",
         "Ixway.AskQuestions.*",
         "Ixway.Agents",
         "Ixway.Agents.*",
         "Lemieux",
         "Lemieux.*"
       ], except: []},

      # ADR-0281: the control MCP is a management-plane surface. It reads
      # Postgres and acts with a person's authority, so no request-path
      # module may reach it — the `Repo` rule above with one indirection.
      # The shaping-retrieval `/mcp` is request path and is named here for
      # the same reason. Phantom, the control MCP's protocol base, is held
      # to the same line: the retrieval channel speaks its own JSON. No
      # excepts.
      {[
         "IxwayWeb.Plugs.Gateway",
         "IxwayWeb.Plugs.Gateway.*",
         "IxwayWeb.Plugs.SystemOne",
         "Ixway.SystemOne.*",
         "Ixway.Dialect",
         "Ixway.Dialect.*",
         "Ixway.Egress",
         "Ixway.Egress.*",
         "Ixway.Gateway.*",
         "Ixway.Metrics",
         "Ixway.Metrics.*",
         "Ixway.Shape",
         "Ixway.Shape.*",
         "Ixway.Observe",
         "IxwayWeb.Plugs.Retrieval"
       ], ["Ixway.MCP", "Ixway.MCP.*", "IxwayWeb.MCP", "IxwayWeb.MCP.*", "Phantom", "Phantom.*"],
       except: []},

      # And the loop never touches the primary: `get_session` is a fixed
      # Query spec, never a `Repo` read, which is what lets ADR-0066's gate
      # hold by construction. The one primary write — the audit row per
      # question — lives in `Ixway.AskQuestions`, outside this namespace
      # on purpose, the way saved queries sit outside `Ixway.Query.*`.
      # The one primary read — stored content behind `get_content`, under
      # its own consent (ADR-0138) — lives in `Ixway.AskContent` for the
      # same reason, and reads nothing until a Query spec under the
      # caller's scope has returned the row it names. A second read path
      # belongs there, behind that check, not in this namespace.
      #
      # The question UI is one component the page and the every-page drawer
      # both render (ADR-0141), and the drawer's page context is derived
      # from the router and the page's own filter codec; none of the three
      # reads the primary either.
      # ADR-0151 also delegates current global consent checks through ReadPolicy;
      # it does not permit direct primary SQL or analytical reads in this layer.
      {[
         "Ixway.Ask",
         "Ixway.Ask.*",
         "IxwayWeb.AskLive",
         "IxwayWeb.AskLive.*",
         "IxwayWeb.AskPanel",
         "IxwayWeb.AskDrawerLive",
         "IxwayWeb.AskContext"
       ], ["Ixway.Repo", "Ixway.Repo.*"], except: []}
    ]
  ]
]
