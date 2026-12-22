defmodule Ixway.Audit do
  @moduledoc """
  Runs the derivation invariants against the **live corpus** rather than a fixture.

      mix ixway.audit
      mix ixway.audit --since 2026-08-01
      mix ixway.audit --strict     # non-zero exit on any finding
      mix ixway.audit --detail     # list the members of the counted classes

  ## Findings and notes

  A check reports **findings**, which are flags and which `--strict` gates
  on, and may also report **notes**, which are counted facts about states
  that are expected. A re-derive leaves labels describing content that no
  longer exists; that is ADR-0033 working, not a defect, and printing one
  line per row buried the two real findings of the run that motivated
  ADR-0035 under 685 lines of residue. An audit whose output is mostly
  expected residue is one an operator stops reading, and then it stops
  catching the part that matters — ADR-0015's lesson applied to reporting
  rather than to fixtures.

  ## Why this exists

  Every invariant in this project was asserted against a hand-seeded fixture
  and never against the running system, and that gap is what let a set of real
  defects ship green: a flame tree that never rebuilt under sustained traffic,
  output attributions of zero labelled `usage_exact`, and the repeat rule
  specified but unimplemented. All three were visible in one SQL query
  against a day of real traffic and invisible to the fixture-based suite.

  Fixtures prove the code does what it did when someone wrote it down. This
  proves the deployment is currently sound — a different question, and the one
  an operator actually has.

  Findings are **descriptive, not fatal**, by default. Several of these
  conditions are legitimately transient (a tree mid-throttle, a request mid-
  derivation), and an auditor that cries wolf gets ignored — the same reasoning
  `Ixway.Observe.Chain` applies to unverifiable rows. Use `--strict` in CI
  against a quiesced deployment.
  """

  import Ecto.Query

  alias Ixway.Audit.{Check, Runner}
  alias Ixway.Billing.Savings
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.Execution.Audit, as: ExecutionAudit
  alias Ixway.Gateway.{Backend, Registry}

  alias Ixway.Observe.{
    Agents,
    CacheTruth,
    CaptureBody,
    Chain,
    Extract,
    Message,
    Rollups,
    Routing,
    ShapeSavings,
    Shaping,
    Spend,
    TokenAttribution,
    Tokenizer,
    ToolCalls,
    Tree,
    Vocabulary,
    Waste
  }

  alias Ixway.Observe.Extract.WorkProducts

  # How many of the most recent chunked captures `capture_integrity/0`
  # reassembles: enough to catch a writer or sweep defect within a day of
  # traffic, bounded so the check costs one read however large the store.
  @chunked_capture_sample 200

  # How many of the most recent requests the two block-storage checks read
  # (ADR-0146): a sequence that does not reconstruct, and a reference to a
  # block that is gone, are writer or sweep defects, so a day of traffic is
  # where they show — and a bounded sample keeps each check one read.
  @block_sample 500
  alias Ixway.Observe.Outputs.Audit, as: OutputsAudit
  alias Ixway.Observe.Routing.Classifier.WrapperInventory
  alias Ixway.Org.Audit, as: OrgAudit
  alias Ixway.Repo

  @doc """
  Every check's findings as `{name, findings}`, without printing anything.

  Exposed because the audit's *calibration* is itself a correctness surface —
  the two ADR-0029 exclusions each have to swallow one case and keep flagging
  its neighbour, and a comment asserting that is not a test. A check that
  quietly stops returning rows is indistinguishable from a clean deployment,
  which is the failure mode this task exists to prevent in the first place.

  Notes are **not** findings (ADR-0035) and never appear here, so a check
  reporting an expected state with a count cannot read as a flag to a caller.
  """
  @spec findings(since :: DateTime.t() | nil, opts :: keyword()) ::
          [{String.t(), [String.t()]}]
  def findings(since \\ nil, opts \\ []) do
    Enum.map(check_results(since, opts), fn {name, found} ->
      {name,
       Enum.flat_map(found, fn
         {:note, _text} -> []
         {:unverifiable, text} -> ["unverifiable: " <> text]
         text -> [text]
       end)}
    end)
  end

  # The one traversal both the printed report and `findings/2` read, so the
  # shape an operator sees and the shape a test asserts cannot drift apart.
  @doc false
  @spec check_results(DateTime.t() | nil, keyword()) ::
          [{String.t(), [String.t() | {:note, String.t()} | {:unverifiable, String.t()}]}]
  def check_results(since, opts) do
    Enum.map(checks(Keyword.put(opts, :since, since)), fn check -> {check.name, check.run.()} end)
  end

  @doc "Bounded execution; incomplete or historical resumed coverage is never OK."
  @spec run(since :: DateTime.t() | nil, opts :: keyword()) :: map()
  def run(since \\ nil, opts \\ []) do
    Runner.run(
      checks(Keyword.put(opts, :since, since)),
      Keyword.put(opts, :since, since)
    )
  end

  @doc "Every applicable check, with its real scope and resource behavior."
  @spec checks(opts :: keyword()) :: [Check.t()]
  def checks(opts \\ []) do
    detail = [detail: opts[:detail] == true]
    since = opts[:since]
    scoped = "requests requested_at since; current mappings/classes where required"
    bounded = "scoped joins/aggregates; statement and whole-check deadline apply"
    request_scope = "requests requested_at since"
    relationship = "relationship joins; detail expands grouped findings"

    [
      check(
        "over-attribution",
        "over-attribution",
        request_scope,
        "request window pushed into attribution aggregation",
        fn -> over_attributed(since) end
      ),
      check(
        "output-attribution-exactness",
        "output attribution exactness",
        request_scope,
        "request window pushed into attribution aggregation",
        fn -> output_mismatched(since) end
      ),
      check("zero-token-exact-labels", "zero-token exact labels", scoped, bounded, fn ->
        zero_exact(since)
      end),
      check(
        "incomplete-stream-accounting",
        "incomplete stream accounting",
        request_scope,
        "scoped aggregate counts; legacy interrupted zero usage is unverifiable",
        fn ->
          incomplete_stream_accounting(since)
        end
      ),
      check(
        "catalogue-coverage-contract",
        "catalogue coverage contract",
        request_scope,
        "two scoped aggregate counts",
        fn -> catalogue_coverage(since) end
      ),
      check(
        "flame-tree-conservation",
        "flame tree conservation",
        "all sessions; since does not narrow",
        "paged session IDs; each complete session tree remains indivisible",
        fn -> tree_divergence(since) end
      ),
      check("derivation-coverage", "derivation coverage", scoped, bounded, fn ->
        underived(since)
      end),
      check(
        "token-count-coverage",
        "token count coverage",
        "all content-bearing blocks first seen over two hours ago; since does not narrow",
        "aggregate count",
        fn -> uncounted_blocks() end
      ),
      check(
        "orphaned-background-jobs",
        "orphaned background jobs",
        "all executing jobs older than one hour",
        "aggregate count",
        fn -> orphaned_jobs(since) end
      ),
      check("unlabelled-prefix-breaks", "unlabelled prefix breaks", scoped, bounded, fn ->
        unlabelled_breaks(since)
      end),
      check(
        "accreted-thread-coverage",
        "accreted thread coverage",
        "requests by requested_at since; message provenance global",
        "anti-join count plus global provenance aggregate",
        fn -> threadless_accretions(since) end
      ),
      check(
        "ledger-chain",
        "ledger chain",
        "all retained chains and anchors; since does not narrow",
        "500-row cursor; continuous predecessor state, all retained rows counted",
        fn -> chain_findings(since) end
      ),
      check("rollup-conservation", "rollup conservation", scoped, bounded, fn ->
        Rollups.conservation_findings(since)
      end),
      check("spend-dimension-conservation", "spend dimension conservation", scoped, bounded, fn ->
        Spend.conservation_findings(since)
      end),
      # The resolved tree plus its unattributed bucket must still equal the
      # ledger, and the identity bindings it resolves through must be sound.
      # Coverage rides along as a note — an OpenAI-dialect fleet that asserts
      # nothing is unattributed by construction, not by defect.
      check("org-spend-conservation", "org spend conservation", scoped, bounded, fn ->
        OrgAudit.conservation_findings(since)
      end),
      check("org-activity-conservation", "org activity conservation", scoped, bounded, fn ->
        OrgAudit.activity_findings(since)
      end),
      check(
        "identity-integrity",
        "identity integrity",
        "global identity integrity plus requested_at since coverage",
        "global joins and aggregates",
        fn -> OrgAudit.integrity_findings(since) end
      ),
      # ADR-0086: a routing default is the one thing the org tree feeds the
      # request path, so it is the one place the tree can be wrong in a way a
      # client sees. A dangling default is logged once per node on the hot
      # path and lost to the next restart; a recorded policy the tree did not
      # hold at `requested_at` is the projection wrong rather than merely
      # late; and the share of policy-routed requests that attribute to
      # somebody else is a note, because decision 2 permits exactly that.
      check(
        "routing-policy-integrity",
        "routing policy integrity",
        "global current defaults plus requested_at since history",
        "current control plane and scoped historical joins",
        fn -> OrgAudit.routing_policy_findings(since) end
      ),
      check(
        "savings-ledger-identity",
        "savings ledger identity",
        request_scope,
        "scoped aggregates; finding examples capped at 50 per class, not total violation counts",
        fn -> Savings.identity_findings(since) end
      ),
      check(
        "sidecar-holdout-integrity",
        "sidecar holdout integrity",
        request_scope,
        "scoped aggregates; finding examples capped at 50 per class, not total violation counts",
        fn -> Savings.holdout_findings(since) end
      ),
      check(
        "waste-partition",
        "waste partition",
        request_scope,
        "scoped aggregates; finding examples capped at 50 per class, not total violation counts",
        fn -> Waste.partition_findings(since) end
      ),
      check("cache-miss-partition", "cache-miss partition", scoped, bounded, fn ->
        CacheTruth.partition_findings(since)
      end),
      # ADR-0081: a session that resolved through one intent and switched
      # target owes a recorded cause, and every configured strategy's
      # shadow-versus-dispatch disagreement is reported per intent — rows,
      # not flags, because a shadow run disagreeing is what it is for.
      check(
        "intent-resolution-stickiness",
        "intent resolution stickiness",
        "sessions selected by requested_at since; matching historical decisions",
        "ordered decision scan, not independent requests",
        fn -> Routing.stickiness_findings(since) end
      ),
      check("strategy-shadow-disagreement", "strategy shadow disagreement", scoped, bounded, fn ->
        Routing.disagreement_findings(since)
      end),
      # ADR-0083: a routing default overrides the client's model by design,
      # but never below the tier that model is declared at. A finding, not a
      # note — the two checks above cannot see this one, because a consistent
      # downgrade is perfectly sticky and perfectly in agreement with itself.
      # ADR-0086 widened it to all three levels a default can come from, and
      # a finding names the level and its subject.
      check("default-intent-downgrade", "default intent downgrade", scoped, bounded, fn ->
        Routing.downgrade_findings(since)
      end),
      check("shaping-arm-stickiness", "shaping arm stickiness", scoped, bounded, fn ->
        Shaping.arm_findings(since)
      end),
      check(
        "shaped-chain-continuity",
        "shaped chain continuity",
        "requests requested_at since plus their historical predecessors",
        "windowed rows and full predecessor links",
        fn -> Shaping.continuity_findings(since) end
      ),
      check("shaping-savings-conservation", "shaping savings conservation", scoped, bounded, fn ->
        ShapeSavings.conservation_findings(since)
      end),
      check(
        "tool-call-pairing",
        "tool-call pairing",
        "tool/agent/message inserted_at since; commit coverage also uses output inserted_at",
        "scoped relationship joins",
        fn -> ToolCalls.pairing_findings(since) end
      ),
      # The client-asserted agent graph (ADR-0113). Coverage, not defect: a
      # parent named but never seen and a session with two roots are both
      # things a harness can legitimately produce, and both are things an
      # operator wants to see rather than have smoothed over.
      check(
        "agent-graph",
        "asserted agent graph",
        "agents inserted_at since",
        "scoped agent scans",
        fn -> Agents.graph_findings(since) end
      ),
      # Every stored value of a categorical column the dashboards filter by
      # is one the filter vocabulary can name — a value a chip cannot select
      # is a finding.
      check(
        "dimension-vocabulary",
        "dimension vocabulary",
        "requests by requested_at since; other vocabularies global",
        "distinct categorical scans",
        fn -> Vocabulary.findings(since) end
      ),
      check(
        "work-product-integrity",
        "work-product integrity",
        "work-product inserted_at since",
        relationship,
        fn -> WorkProducts.integrity_findings(since, detail) end
      ),
      # Outputs (ADR-0067): the durable entity behind the ledger. A PR
      # create whose result is its URL with no output is a defect; a commit
      # anchored only to its command is coverage; an exact locator is
      # checked against bytes while they exist and called unverifiable
      # after; the label's hard kinds and the outputs agree per turn.
      check(
        "output-PR-coverage",
        "output PR coverage",
        "tool/agent/message inserted_at since; commit coverage also uses output inserted_at",
        "scoped relationship joins",
        fn -> OutputsAudit.pull_request_findings(since) end
      ),
      check(
        "output-commit-coverage",
        "output commit coverage",
        "tool/agent/message inserted_at since; commit coverage also uses output inserted_at",
        "scoped relationship joins",
        fn -> OutputsAudit.commit_findings(since) end
      ),
      check(
        "output-exact-locators",
        "output exact locators",
        "output/message inserted_at since",
        "scoped records; exact locators read full retained payloads",
        fn -> OutputsAudit.exact_locator_findings(since) end
      ),
      check(
        "output-work-product-agreement",
        "output work-product agreement",
        "output/message inserted_at since",
        "scoped records; exact locators read full retained payloads",
        fn -> OutputsAudit.agreement_findings(since) end
      ),
      check("output-links", "output links", "work-product inserted_at since", relationship, fn ->
        OutputsAudit.link_findings(since)
      end),
      check(
        "output-PR-products",
        "output PR products",
        "work-product inserted_at since",
        relationship,
        fn -> OutputsAudit.pull_request_product_findings(since) end
      ),
      check("extraction-loop-termination", "extraction loop termination", scoped, bounded, fn ->
        Extract.loop_findings(since)
      end),
      # ADR-0039's lesson applied from the start: an eligible turn
      # that was never offered to the embedder is a finding, not a mystery.
      # Reports nothing when intel is off on this node. Whole-corpus scan on
      # purpose — coverage is a stock question, not a flow one.
      check(
        "fingerprint-coverage",
        "fingerprint coverage",
        "all eligible turns/current generation; inactive when intel is off",
        "global eligibility aggregate",
        fn -> Ixway.Intel.coverage_findings() end
      ),
      check(
        "insight-memo-health",
        "insight memo health",
        "insights inserted_at since; referenced anchors/digests global",
        "scoped insights with global anchor lookups; fresh process memo",
        fn -> Extract.memo_findings(since, detail) end
      ),
      check(
        "call-anchor-health",
        "call anchor health",
        "all selected calls, queued jobs and anchors",
        "global joins and anchor scan",
        fn -> Extract.call_anchor_findings(since) end
      ),
      check(
        "session-anchor-health",
        "session anchor health",
        "all settled sessions plus since-scoped orphan insights",
        "global joins and scoped insight scan",
        fn -> Extract.session_anchor_findings(since) end
      ),
      check(
        "application-execution-integrity",
        "application execution integrity",
        "trace/span started_at, correlation inserted_at, event observed_at, conflict last_seen_at since; complete selected trace fingerprints",
        "mixed-clock joins and trace walks",
        fn -> ExecutionAudit.findings(since) end
      ),
      # ADR-0089's wrapper list is evidence-led: show only leading tag names
      # and frequencies from a bounded stored-opening sample, never content.
      # This is a note rather than a finding; an observed tag needs a human
      # confirmation against its stored block before it becomes a rule.
      check(
        "harness-wrapper-inventory",
        "harness wrapper inventory",
        "opening messages by inserted_at since; newest 1000 sample",
        "intentional bounded inventory, not a full wrapper census",
        fn -> WrapperInventory.notes(since) end
      ),
      check(
        "raw-capture-growth",
        "raw capture growth",
        "all raw captures; since does not narrow",
        "aggregate scans stored body byte lengths and the chunk store",
        fn -> capture_growth(since) end
      ),
      check(
        "capture-chunk-integrity",
        "capture chunk integrity",
        "the #{@chunked_capture_sample} most recent chunked captures; since does not narrow",
        "one indexed read of the sample's chunks",
        fn -> capture_integrity() end
      ),
      check(
        "block-sequence-integrity",
        "block sequence integrity",
        "the #{@block_sample} most recent requests' block sequences; since does not narrow",
        "one read of the sample's chain rows",
        fn -> sequence_integrity() end
      ),
      check(
        "block-reference-integrity",
        "block reference integrity",
        "block references of the #{@block_sample} most recent requests and tool calls; since does not narrow",
        "one probe of content_blocks per sampled reference",
        fn -> reference_integrity() end
      ),
      check(
        "codex-target-integrity",
        "codex target integrity",
        "every managed Codex backend in the current topology and its account's policy; since does not narrow",
        "one read of the registry and one of the account table",
        fn -> codex_target_findings() end
      )
    ]
  end

  # A managed Codex model is routable only when three declarations agree:
  # the account's policy names it, the account's `codex-<uuid>` backend
  # lists it in `gateway.topology`, and the account is active. A
  # model named in one place and not the other is silently unroutable — the
  # client sees a 404 or a policy refusal, and the operator sees a policy
  # they just saved — so each disagreement is a finding, and an inactive
  # account is a note, because its models vanish from `/v1/models` for as
  # long as it stays that way.
  defp codex_target_findings do
    accounts = Map.new(CodexAccounts.list(), &{&1.id, &1})

    Registry.backends()
    |> Enum.filter(&is_binary(Map.get(&1, :codex_account_id)))
    |> Enum.sort_by(& &1.id)
    |> Enum.flat_map(fn backend ->
      case Map.fetch(accounts, backend.codex_account_id) do
        :error ->
          [
            "backend #{backend.id} names Codex account #{backend.codex_account_id}, " <>
              "which is not in the account table: nothing it lists can dispatch"
          ]

        {:ok, account} ->
          codex_backend_findings(backend, account)
      end
    end)
  end

  defp codex_backend_findings(backend, account) do
    topology = backend |> Backend.served_models() |> MapSet.new()
    policy = MapSet.new(Map.get(account.policy || %{}, "models") || [])
    label = codex_label(account)

    only_topology =
      for model <- Enum.sort(MapSet.difference(topology, policy)) do
        "backend #{backend.id} lists #{model}, which the policy of #{label} does not allow: " <>
          "requests for it are refused with model_not_allowed"
      end

    only_policy =
      for model <- Enum.sort(MapSet.difference(policy, topology)) do
        "#{label} allows #{model}, which backend #{backend.id} does not list in " <>
          "gateway.topology: requests for it answer 404 unless an alias or intent targets it"
      end

    state =
      if account.state == "active",
        do: [],
        else: [
          {:note,
           "#{label} is #{account.state}; none of its models are advertised or routable " <>
             "until it is active"}
        ]

    only_topology ++ only_policy ++ state
  end

  defp codex_label(%{label: label, id: id}) when is_binary(label) and label != "",
    do: ~s|Codex account "#{label}" (#{id})|

  defp codex_label(%{id: id}), do: "Codex account #{id}"

  defp check(id, name, scope, resource, run),
    do: %Check{id: id, name: name, scope: scope, resource: resource, run: run}

  # A request may never attribute more than it was billed. This is the one
  # finding that is always a defect: it means a number was invented.
  defp over_attributed(since) do
    Repo.all(
      from r in scoped("gateway_requests", since),
        join: a in subquery(input_sums(since)),
        on: a.gateway_request_id == r.id,
        where: not is_nil(r.total_input_tokens) and a.total > r.total_input_tokens,
        select: %{id: type(r.id, Ecto.UUID), billed: r.total_input_tokens, attributed: a.total}
    )
    |> Enum.map(fn row ->
      "request #{row.id} attributed #{row.attributed} of #{row.billed} billed input tokens"
    end)
  end

  # Output is budgeted at billed output tokens, so its attributions must sum
  # to exactly that. A shortfall means the budget leaked somewhere.
  defp output_mismatched(since) do
    Repo.all(
      from r in scoped("gateway_requests", since),
        join: a in subquery(output_sums(since)),
        on: a.gateway_request_id == r.id,
        where: fragment("(?->>'output_tokens')::bigint", r.usage) != a.total,
        select: %{
          id: type(r.id, Ecto.UUID),
          billed: fragment("(?->>'output_tokens')::bigint", r.usage),
          attributed: a.total
        }
    )
    |> Enum.map(fn row ->
      "request #{row.id} attributed #{row.attributed} of #{row.billed} billed output tokens"
    end)
  end

  # A zero wearing an exactness label is worse than an honest estimate: it is
  # an invented measurement with the most confident possible presentation. Input-side
  # thinking is the one legitimate case and is excluded.
  defp zero_exact(since) do
    Repo.all(
      from a in TokenAttribution,
        join: r in "gateway_requests",
        on: r.id == type(a.gateway_request_id, :binary_id),
        join: c in "content_blocks",
        on: c.hash == a.block_hash,
        where: a.tokens == 0 and a.method == "usage_exact",
        where: not (a.direction == "input" and c.block_type in ["thinking", "redacted_thinking"]),
        # Output-side thinking pinned at zero is legitimate when — and only
        # when — the provider's usage *explicitly* reports zero reasoning
        # tokens; observed on real fable-5 traffic beside a streamed thinking
        # block. An absent count is nil, and the `coalesce` is what makes that
        # case still flag: bare, the comparison is NULL, `NOT (TRUE AND NULL)`
        # is NULL, and the row is dropped from the result — silently excluding
        # the `nil || 0` invention this exclusion was written to preserve.
        where:
          not (a.direction == "output" and c.block_type in ["thinking", "redacted_thinking"] and
                 fragment("coalesce((?->>'reasoning_tokens')::bigint = 0, false)", r.usage)),
        where: ^since_clause(since),
        group_by: [a.direction, c.block_type],
        select: {a.direction, c.block_type, count(a.id)}
    )
    |> Enum.map(fn {direction, block_type, count} ->
      "#{count} #{direction} #{block_type} attribution(s) claim usage_exact for zero tokens"
    end)
  end

  # Derivation's definition of done, on live data, reported as a gap rather than
  # a failure: a divergence is expected while a session is active.
  #
  # Computed rather than read, because `flame_nodes` is a cache and is allowed
  # to lag a live session — comparing the *stored* root would report every
  # active conversation. What is worth auditing is the builder's invariant:
  # the tree `Tree.compute/1` produces claims every live attribution and no
  # more, so a divergence here is a real defect rather than a stale cache.
  defp tree_divergence(_since) do
    session_ids(nil)
    |> Enum.flat_map(fn session_id ->
      attributed = session_attributed(session_id)
      root = session_id |> Tree.compute() |> Enum.find(&(&1.sort_key == "0000"))

      cond do
        is_nil(root) and attributed > 0 ->
          ["session #{session_id} has #{attributed} attributed tokens and no tree"]

        root && root.total_tokens != attributed ->
          [
            "session #{session_id} tree computes #{root.total_tokens} but rows sum to " <>
              "#{attributed} — conservation is broken, not merely stale"
          ]

        true ->
          []
      end
    end)
  end

  defp session_ids(after_id) do
    Stream.resource(
      fn -> after_id end,
      fn
        :done ->
          {:halt, :done}

        cursor ->
          query = from s in "sessions", order_by: s.id, limit: 500, select: type(s.id, Ecto.UUID)

          query =
            if cursor, do: from(s in query, where: s.id > type(^cursor, :binary_id)), else: query

          case Repo.all(query) do
            [] -> {:halt, :done}
            rows -> {rows, if(length(rows) < 500, do: :done, else: List.last(rows))}
          end
      end,
      fn _ -> :ok end
    )
  end

  # The local tokenizer is on by default (ADR-0071) and degrades to the
  # character estimate *silently*: a dead one reads exactly like a deployment
  # that never turned it on, so the invariant is checked against the running
  # system (ADR-0015).
  #
  # Two hours, because the counting pass is hourly and one interval of slack
  # keeps a slow run from reading as a fault.
  #
  # Deliberately the *outcome* and not the cause: asking
  # `Ixway.Observe.Tokenizer` why it is down would resolve it, and resolving
  # fetches ~9MB from the model hub, which an audit must not do as a side
  # effect. The cause is `ixway_observe_tokenizer_reloads_total` on
  # `/metrics`.
  defp uncounted_blocks do
    if Tokenizer.configured?(), do: uncounted_finding(), else: []
  end

  defp uncounted_finding do
    settled = DateTime.add(DateTime.utc_now(), -2 * 3600, :second)

    count =
      Repo.aggregate(
        from(c in "content_blocks",
          where: not is_nil(c.content) and is_nil(c.token_len),
          where: c.first_seen_at < ^settled
        ),
        :count
      )

    if count > 0,
      do: [
        "#{count} stored block(s) older than two hours carry no local token count, " <>
          "though a tokenizer is configured; their spans weigh by character estimate"
      ],
      else: []
  end

  defp underived(since) do
    count =
      Repo.aggregate(
        from(r in scoped("gateway_requests", since),
          where: is_nil(r.derived_at),
          where: r.requested_at < ^DateTime.add(DateTime.utc_now(), -300, :second)
        ),
        :count
      )

    if count > 0,
      do: ["#{count} request(s) settled over five minutes ago are still underived"],
      else: []
  end

  # The finding that motivated Oban's Lifeline plugin: a job whose node died
  # stays `executing` forever and its work is silently lost.
  defp orphaned_jobs(_since) do
    cutoff = DateTime.add(DateTime.utc_now(), -3600, :second)

    count =
      Repo.aggregate(
        from(j in "oban_jobs", where: j.state == "executing" and j.attempted_at < ^cutoff),
        :count
      )

    if count > 0,
      do: ["#{count} job(s) have been executing for over an hour — likely orphaned by a restart"],
      else: []
  end

  # Two different facts hid under one number here. A request the graph could
  # see (walked blocks present) with no parent and no diagnosed break is a
  # defect — `PrefixGraph.resolve/1` labels every eligible root. A request
  # whose body never walked to blocks is *ineligible*, its nil break honest —
  # and worth its own line, because it means the walk does not cover that
  # body shape (805 legacy `/v1/completions` rows, until the walk learned
  # them; `mix ixway.reingest --rewalk` re-walks stored bytes). A System One
  # judge call is not such a shape: it settles with usage but stores only its
  # model and input hash, never messages (ADR-0283), so it has nothing to walk.
  # Nor is an embeddings request, which settlement declines to walk because
  # its `input` is not a conversation (ADR-0293).
  #
  # Nor is a body the observe producer shed past its degrade watermark: the
  # row says so (`request_body_shed`), and no re-walk can recover bytes that
  # were never stored. It stays a finding rather than a note. Degrading is
  # designed behaviour, but it is lost observation — the durability proof
  # reports a degraded cohort's capture as unconfirmed, not complete — and a
  # quiesced `--strict` run should not see it.
  defp unlabelled_breaks(since) do
    undiagnosed =
      Repo.aggregate(
        from(r in scoped("gateway_requests", since),
          where: is_nil(r.prefix_parent_id) and is_nil(r.prefix_break),
          where: not is_nil(r.derived_at) and not is_nil(r.total_input_tokens),
          where: not is_nil(r.first_block_hash)
        ),
        :count
      )

    %{shed: shed, unwalked: unwalked} =
      Repo.one(
        from(r in scoped("gateway_requests", since),
          where: not is_nil(r.derived_at) and not is_nil(r.total_input_tokens),
          where: is_nil(r.first_block_hash),
          where:
            is_nil(r.ingress_dialect) or
              r.ingress_dialect not in ["system_one", "openai_embeddings"],
          select: %{
            shed: filter(count(), r.request_body_shed == true),
            unwalked: filter(count(), coalesce(r.request_body_shed, false) == false)
          }
        )
      )

    List.flatten([
      if undiagnosed > 0 do
        ["#{undiagnosed} eligible request(s) have neither a prefix parent nor a diagnosed break"]
      else
        []
      end,
      if unwalked > 0 do
        [
          "#{unwalked} request(s) carry usage but no walked blocks — a body shape the walk " <>
            "does not cover; `mix ixway.reingest --rewalk` re-walks stored bytes"
        ]
      else
        []
      end,
      if shed > 0 do
        [
          "#{shed} request(s) carry usage but no walked blocks because their body was shed " <>
            "under observation-queue pressure (`observe.degrade_queue_*`); nothing was " <>
            "stored, so they cannot be re-walked"
        ]
      else
        []
      end
    ])
  end

  # A request marked accreted with **no thread at all** is spend no turn,
  # session view or purpose split can place, and unlike an un-accreted request
  # it is never retried, since `accretable?/1` requires a nil `accreted_at`.
  #
  # The provenance split rides along as a note rather than a flag:
  # reconstructing a thread from a rendered prompt is a weaker claim than
  # reading one the client sent, and ADR-0036 requires a coverage report to
  # state both rather than sum them.
  defp threadless_accretions(since) do
    threadless =
      Repo.aggregate(
        from(r in scoped("gateway_requests", since),
          as: :request,
          where: not is_nil(r.accreted_at),
          # ADR-0144: a thread's length is recorded with it, whether its
          # messages are explicit rows or its parent's plus what it minted.
          where: coalesce(r.thread_len, 0) == 0
        ),
        :count
      )

    List.flatten([
      if threadless > 0 do
        [
          "#{threadless} request(s) are marked accreted with an empty thread — their spend " <>
            "cannot be placed and they will not be retried; `mix ixway.reingest " <>
            "--reset-accretion --session <id>` rebuilds"
        ]
      else
        []
      end,
      provenance_note()
    ])
  end

  defp provenance_note do
    counts =
      Repo.all(from m in Message, group_by: m.provenance, select: {m.provenance, count(m.id)})
      |> Map.new()

    reconstructed = Map.get(counts, "template", 0) + Map.get(counts, "prompt", 0)

    if reconstructed > 0 do
      [
        {:note,
         "#{Map.get(counts, "client", 0)} message(s) the client sent, " <>
           "#{Map.get(counts, "template", 0)} reconstructed from a chat template, " <>
           "#{Map.get(counts, "prompt", 0)} held as a whole prompt — inferred threads " <>
           "are a weaker claim than asserted ones and are not summed with them (ADR-0036)"}
      ]
    else
      []
    end
  end

  defp chain_findings(_since) do
    report = Chain.verify([])

    found =
      Enum.map(report.findings, fn finding ->
        "chain #{finding.chain_id} @ #{finding.seq}: #{finding.kind} — #{finding.detail}"
      end)

    gaps =
      Enum.map(report.unverifiable, fn finding ->
        {:unverifiable, "chain #{finding.chain_id} @ #{finding.seq}: #{finding.detail}"}
      end)

    found ++
      gaps ++
      [{:note, "#{report.rows} retained ledger rows across #{length(report.chains)} chains"}]
  end

  # Not a correctness finding — a capacity one. Raw capture has no bound
  # beyond the retention sweep, and on a busy installation it is usually the largest
  # table by an order of magnitude. Counted as stored: inline bodies (every
  # response, and requests written before ADR-0144) plus the chunk store that
  # holds the rest once.
  defp capture_growth(_since) do
    captures =
      Repo.one(
        from c in "raw_captures",
          select: %{
            count: count(c.id),
            bytes:
              sum(
                fragment(
                  "octet_length(coalesce(?, ''::bytea)) + octet_length(coalesce(?, ''::bytea))",
                  c.response_body,
                  c.request_body
                )
              )
          }
      )

    chunks = Repo.one(from k in "capture_chunks", select: coalesce(sum(k.byte_len), 0))
    bytes = (captures.bytes || 0) + chunks

    if bytes > 1_000_000_000 do
      ["raw captures hold #{div(bytes, 1_000_000)} MB across #{captures.count} rows"]
    else
      []
    end
  end

  # ADR-0144. The sweep cannot delete a chunk a capture still names, so a
  # capture that does not reassemble is a bug in the writer or the sweep —
  # and one the reader would otherwise meet only as a body gone quiet.
  defp capture_integrity do
    captures =
      Repo.all(
        from c in "raw_captures",
          where: not is_nil(c.request_chunks),
          order_by: [desc: c.inserted_at],
          limit: @chunked_capture_sample,
          select: %{
            gateway_request_id: type(c.gateway_request_id, Ecto.UUID),
            request_body: c.request_body,
            request_chunks: c.request_chunks,
            request_sha256: c.request_sha256
          }
      )

    captures
    |> Enum.zip(CaptureBody.request_bodies(captures))
    |> Enum.filter(fn {_capture, body} -> is_nil(body) end)
    |> Enum.map(fn {capture, _body} ->
      "capture of request #{capture.gateway_request_id} does not reassemble from its chunks"
    end)
  end

  # ADR-0146: a sequence is the union of the ranges its chain names, so a
  # row missing from a request it names — deleted without the sequence being
  # written out first — leaves it shorter than it says it is, and every
  # reader of its input quietly short.
  defp sequence_integrity do
    %{rows: rows} =
      Repo.query!(
        """
        WITH sample AS (
          SELECT s.gateway_request_id, s.len, s.chain_ids, s.chain_from, s.chain_to
          FROM gateway_requests g
          JOIN block_sequences s ON s.gateway_request_id = g.id
          ORDER BY g.requested_at DESC
          LIMIT $1
        )
        SELECT s.gateway_request_id, s.len, count(rb.position), count(DISTINCT rb.position)
        FROM sample s
        LEFT JOIN LATERAL (
          SELECT rb.position
          FROM unnest(s.chain_ids, s.chain_from, s.chain_to) AS c(id, lo, hi)
          JOIN request_blocks rb
            ON rb.gateway_request_id = c.id AND rb.direction = 'input'
           AND rb.position >= c.lo AND rb.position < c.hi
        ) rb ON true
        GROUP BY s.gateway_request_id, s.len
        HAVING count(rb.position) <> s.len OR count(DISTINCT rb.position) <> s.len
        """,
        [@block_sample]
      )

    for [id, len, found, _distinct] <- rows do
      "block sequence of request #{Ecto.UUID.load!(id)} reconstructs #{found} of its #{len} blocks"
    end
  end

  # ADR-0146 dropped the foreign keys into `content_blocks`: the sweep holds
  # a lock the writers share instead, and this is how a defect in that
  # arrangement shows.
  defp reference_integrity do
    %{rows: rows} =
      Repo.query!(
        """
        WITH recent AS (
          SELECT id FROM gateway_requests ORDER BY requested_at DESC LIMIT $1
        ), calls AS (
          SELECT use_block_hash, result_block_hash FROM tool_calls
          ORDER BY inserted_at DESC LIMIT $1
        ), refs AS (
          SELECT 'request_blocks' AS source, rb.block_hash AS hash
          FROM request_blocks rb JOIN recent r ON r.id = rb.gateway_request_id
          UNION ALL
          SELECT 'token_attributions', ta.block_hash
          FROM token_attributions ta JOIN recent r ON r.id = ta.gateway_request_id
          WHERE ta.block_hash IS NOT NULL
          UNION ALL
          SELECT 'message_blocks', mb.block_hash
          FROM message_blocks mb
          JOIN messages m ON m.id = mb.message_id
          JOIN recent r ON r.id = m.first_request_id
          UNION ALL
          SELECT 'tool_calls', use_block_hash FROM calls WHERE use_block_hash IS NOT NULL
          UNION ALL
          SELECT 'tool_calls', result_block_hash FROM calls WHERE result_block_hash IS NOT NULL
        )
        SELECT refs.source, count(DISTINCT refs.hash)
        FROM refs
        LEFT JOIN content_blocks c ON c.hash = refs.hash
        WHERE c.hash IS NULL
        GROUP BY refs.source
        ORDER BY refs.source
        """,
        [@block_sample]
      )

    for [source, missing] <- rows do
      "#{missing} block(s) that recent #{source} rows reference are missing from content_blocks"
    end
  end

  ## Plumbing

  defp input_sums(since) do
    from a in TokenAttribution,
      join: r in subquery(select(scoped("gateway_requests", since), [r], %{id: r.id})),
      on: type(a.gateway_request_id, :binary_id) == r.id,
      where: is_nil(a.superseded_by) and a.direction == "input",
      group_by: a.gateway_request_id,
      select: %{gateway_request_id: a.gateway_request_id, total: sum(a.tokens)}
  end

  defp output_sums(since) do
    from a in TokenAttribution,
      join: r in subquery(select(scoped("gateway_requests", since), [r], %{id: r.id})),
      on: type(a.gateway_request_id, :binary_id) == r.id,
      where: is_nil(a.superseded_by) and a.direction == "output",
      group_by: a.gateway_request_id,
      select: %{gateway_request_id: a.gateway_request_id, total: sum(a.tokens)}
  end

  defp session_attributed(session_id) do
    Repo.one(
      from a in TokenAttribution,
        join: r in "gateway_requests",
        on: r.id == type(a.gateway_request_id, :binary_id),
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        where: is_nil(a.superseded_by),
        select: coalesce(sum(a.tokens), 0)
    )
    |> to_integer()
  end

  defp incomplete_stream_accounting(since) do
    token_priced =
      from r in scoped("gateway_requests", since),
        where: is_nil(r.cost_basis) or r.cost_basis != "amortized_observed"

    invalid =
      Repo.one(
        from r in token_priced,
          where: fragment("?->>'usage_complete' = 'false'", r.usage),
          where: not is_nil(r.cost_usd) or r.unpriced == false,
          select: count(r.id)
      )

    legacy =
      Repo.one(
        from r in token_priced,
          where: r.stream == true and r.ingress_dialect == "anthropic" and r.interrupted == true,
          where: r.egress_path == "passthrough" and not is_nil(r.cost_usd),
          where: fragment("?->>'usage_complete' IS NULL", r.usage),
          where:
            fragment("?->>'input_tokens' = '0' AND ?->>'output_tokens' = '0'", r.usage, r.usage),
          select: count(r.id)
      )

    findings =
      if invalid > 0,
        do: ["#{invalid} request(s) price incomplete stream usage as a complete token cost"],
        else: []

    if legacy > 0 do
      findings ++
        [
          {:unverifiable,
           "#{legacy} legacy interrupted Anthropic stream(s) recorded zero usage and a cost without completeness evidence; review retained captures or provider records"}
        ]
    else
      findings
    end
  end

  # ADR-0277: a `catalog_partial` row is a floor, never a total — no cost,
  # unpriced, a priced floor and the fees nothing metered. A
  # `catalog_mode_unpriced` row names the billed mode that refused a total.
  defp catalogue_coverage(since) do
    partial =
      Repo.one(
        from r in scoped("gateway_requests", since),
          where: r.cost_basis == "catalog_partial",
          where:
            not is_nil(r.cost_usd) or r.unpriced != true or
              fragment("(?->>'priced_usd') IS NULL", r.cost_breakdown) or
              fragment(
                "coalesce(jsonb_array_length(CASE WHEN jsonb_typeof(?->'unmetered') = 'array' THEN ?->'unmetered' END), 0) = 0",
                r.cost_breakdown,
                r.cost_breakdown
              ),
          select: count(r.id)
      )

    mode =
      Repo.one(
        from r in scoped("gateway_requests", since),
          where: r.cost_basis == "catalog_mode_unpriced",
          where:
            not is_nil(r.cost_usd) or r.unpriced != true or
              fragment("(?->>'reason') IS NULL", r.cost_breakdown),
          select: count(r.id)
      )

    if(partial > 0,
      do: [
        "#{partial} catalog_partial request(s) carry a total, or lack a priced floor or the unmetered fees"
      ],
      else: []
    ) ++
      if mode > 0,
        do: ["#{mode} catalog_mode_unpriced request(s) carry a total or name no billed mode"],
        else: []
  end

  defp scoped(source, nil), do: from(r in source)
  defp scoped(source, since), do: from(r in source, where: r.requested_at >= ^since)

  defp since_clause(nil), do: dynamic([_a, _r], true)
  defp since_clause(since), do: dynamic([_a, r], r.requested_at >= ^since)

  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(nil), do: 0
end
