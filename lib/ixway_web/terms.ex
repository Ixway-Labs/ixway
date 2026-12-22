defmodule IxwayWeb.Terms do
  @moduledoc """
  The reader-facing name and meaning of a stored enum value.

  Every closed axis in the observation plane stores a machine token —
  `pull_request`, `debug_loop`, `usage_exact` — because the token is the
  value: it rides URLs, DOM ids, drill links and the labeler's own prompt,
  and it must not move. What a *reader* sees is a separate question, and
  this module is the only place that answers it. Nothing here is stored,
  compared, or sent upstream; a label is presentation and a definition is
  documentation.

  Two things it deliberately does not do. It does not translate a value
  whose token is its identity — a model name, a backend id, a key name —
  so only `:enum` fields are humanized and `:string` fields are left
  exactly as the ledger recorded them. And it never invents a definition:
  the per-value meanings come from `Ixway.Observe.Extract.Taxonomy`, which
  already writes one line for every activity, domain, archetype, outcome
  and work-product kind because the labeling prompt needs them. The
  dashboard showing the labeler's own words is the point — a second,
  drifting gloss would be worse than none.

  ## Why definitions are keyed by axis, never by value

  `review` is an activity ("evaluate existing work and render judgment")
  *and* a work-product kind ("a delivered evaluation of existing work"),
  and `other` carries a different definition in each of four axes. A
  value-keyed lookup would pick one at random. So a caller names the axis:
  a filter control derives it from the field's declared option source, and
  a table cell names it outright through `IxwayWeb.DashboardComponents.term/1`.

  Values an axis does not define — `unknown` in particular, which is the
  degradation target rather than a label anyone chose — still get a label
  and a definition saying what they are.
  """

  alias Ixway.Observe.{Composition, Harness}
  alias Ixway.Observe.Extract.Taxonomy
  alias Ixway.Observe.RequestOutcome
  alias Ixway.Query.Model

  @typedoc """
  A closed list whose values have reader-facing names. Most also carry a
  definition; `:composition_bucket` carries only names, which is why
  `glossary/1` can be empty for a real axis.
  """
  @type axis ::
          :activity
          | :domain
          | :archetype
          | :outcome
          | :work_product_kind
          | :composition_bucket
          | :harness
          | :request_class
          | :request_outcome
          | :cost_basis

  @typedoc """
  A measure with one reader-facing name everywhere it is shown: the
  vocabulary of "How each measure is shown" in `docs/design-system.md`.
  """
  @type measure ::
          :input
          | :uncached_input
          | :cache_read
          | :cache_write
          | :output
          | :attributed_tokens
          | :billed_tokens
          | :spend
          | :cost
          | :saved
          | :avoidable
          | :api_equivalent
          | :ttft
          | :duration
          | :wait
          | :time
          | :last_activity

  @defined [:activity, :domain, :archetype, :outcome, :work_product_kind]

  # The one name each measure has. A label, column header or tile reads its
  # name from here, so the same quantity never wears two wordings on two pages.
  @measures %{
    input: "Input",
    uncached_input: "Uncached input",
    cache_read: "Cache read",
    cache_write: "Cache write",
    output: "Output",
    attributed_tokens: "Attributed tokens",
    billed_tokens: "Billed tokens",
    spend: "Spend",
    cost: "Cost",
    saved: "Saved",
    avoidable: "Avoidable",
    api_equivalent: "API-equivalent",
    ttft: "TTFT",
    duration: "Duration",
    wait: "Wait",
    # A list's time column, one name per list kind: "Time" when each row is
    # one event (a request, a turn, a finding), "Last activity" when each row
    # is something that keeps happening (a session, a person, a key, a skill).
    time: "Time",
    last_activity: "Last activity"
  }

  # What a token or money name contains, for the (i) beside it. Input is
  # always the total (`Ixway.Pricing.total_input/1`), whatever the provider's
  # raw `input_tokens` excluded. Saved, Avoidable and API-equivalent are not
  # paid money, and their definitions say so.
  @measure_definitions %{
    input: "Uncached input plus cache reads and cache writes.",
    uncached_input: "Input neither read from nor written to the prompt cache.",
    cache_read: "Input served from the provider's prompt cache.",
    cache_write: "Input written to the provider's prompt cache for later requests.",
    output: "Tokens the model generated; reasoning is part of Output, not added to it.",
    attributed_tokens:
      "Tokens assigned to a part of the conversation, such as a content bucket or a skill; may include estimated shares.",
    billed_tokens: "Input plus Output, as the provider reported them for the requests.",
    spend:
      "Money paid for a population of requests: a window, a model, a team or an application.",
    cost: "Money paid for one session, run, request or turn.",
    saved: "Money not paid, measured against the declared baseline; not an invoice.",
    avoidable:
      "Estimated money the findings could have avoided; an exposure, not money paid or saved.",
    api_equivalent:
      "Subscription traffic priced at the provider's list API price; not billed per request."
  }

  # Tokens that read as shouted initialisms rather than words. Bare strings
  # only: a module named in an attribute is a compile-time dependency, which
  # is why the axis tables below are functions (`Ixway.Query.Model` makes the
  # same call for the same reason).
  @initialisms ~w(ok oss slo llm sha url api ttl id ui ux mcp json html cli sql http uuid)

  @unknown_definition "no label survived — the labeler's answer was missing or could not be read"

  # What each request class means to a reader of a session. Not taxonomy
  # prose: the classes are the classifier's (`Ixway.Observe.Classify`), plus
  # the two a timeline draws for a request that has none yet.
  # A harness by its product's own name; "other" is what the session page
  # calls an origin it could not identify.
  @harnesses %{
    "codex" => "Codex",
    "claude_code" => "Claude Code",
    "cursor" => "Cursor",
    "opencode" => "OpenCode",
    "pi" => "Pi",
    "lemieux" => "Lemieux",
    "aider" => "Aider",
    "cline" => "Cline",
    "roo_code" => "Roo Code",
    "kilo_code" => "Kilo Code",
    "continue" => "Continue",
    "zed" => "Zed",
    "goose" => "Goose",
    "copilot_vscode" => "Copilot (VS Code)",
    "copilot_cli" => "Copilot CLI",
    "crush" => "Crush",
    "droid" => "Droid",
    "qwen_code" => "Qwen Code",
    "junie" => "Junie",
    "oh_my_pi" => "oh-my-pi",
    "gemini_cli" => "Gemini CLI",
    "other" => "Unknown"
  }

  # How a request's cost was arrived at (`Ixway.Observe.Settlement`'s
  # `basis`). A request with no basis was priced from the catalogue; a token
  # this table does not know is humanized, and the page keeps the stored
  # token in a tooltip.
  @cost_bases %{
    nil => "Catalogue price",
    "catalog" => "Catalogue price",
    "catalog_partial" => "Catalogue floor, partly unmetered",
    "catalog_mode_unpriced" => "Catalogue, standard request only",
    "subscription_unallocated" => "Subscription, not split per request",
    "fallback_attempts_unallocated" => "Fallback attempts, not allocated",
    "tariff_missing" => "No route tariff",
    "policy_zero" => "$0.00 by pricing policy",
    "estimated_api_equivalent" => "Estimated API equivalent, not billed",
    "local_price_undeclared" => "No local token rate declared",
    "amortized_observed" => "Local hardware, amortized",
    "route_tariff" => "Route tariff",
    "system_one_declared" => "Declared route rate"
  }

  @request_classes %{
    "main" => "The main conversation — the turns the harness's primary agent is driving",
    "subagent" => "Work done by a subagent that the main conversation started",
    "compaction" => "The harness summarizing its own history to free up context",
    "utility" =>
      "Housekeeping outside the conversation, such as generating a title or checking a model",
    "probe" => "A tiny request that checks a model is reachable; it carries no conversation",
    "embedding" => "An embeddings request: text turned into vectors for search; never a turn",
    "ixway_extraction" => "ixway's own labeling calls, describing recorded turns",
    "ixway_classification" => "ixway's own calls to classify traffic when labeling needs a model",
    "ixway_ask" => "A question asked through Ask, answered through this gateway",
    "ixway_qualification" =>
      "Synthetic Intelligence checks and local serving trials, accounted separately from production work",
    "ixway_routing" => "ixway's routing judge, choosing where a request goes",
    "in flight" => "Still running — its class is recorded when it finishes",
    "unclassified" => "No class was recorded for this request"
  }

  # How a request ended, in the words the request pages badge it with
  # (`IxwayWeb.RequestOutcome`). Every value of
  # `Ixway.Observe.RequestOutcome.values/0` has one; a test holds the two
  # lists together.
  @request_outcomes %{
    "ok" => "Served: the backend answered successfully.",
    "failed" =>
      "The backend answered with an error or its response ended early, or ixway could not serve the request, for example because no backend could take it.",
    "refused" =>
      "Refused by this gateway because the key hit its rate limit or budget. Nothing was sent to a backend.",
    "cancelled" => "The client disconnected before the response finished."
  }

  @doc """
  A stored token as a reader sees it: `"pull_request"` → `"Pull request"`.

  Underscores become spaces, the first word is capitalized, and a token that
  is an initialism is shouted (`"ok"` → `"OK"`, `"diverted_slo"` →
  `"Diverted SLO"`). Anything that is not a binary comes back as its own
  `to_string/1`, so a nil-free template never has to guard the call.
  """
  @spec humanize(value :: term()) :: String.t()
  def humanize(value) when is_binary(value) do
    case String.split(value, "_", trim: true) do
      [] -> value
      [first | rest] -> Enum.join([word(first, :lead) | Enum.map(rest, &word(&1, :rest))], " ")
    end
  end

  def humanize(nil), do: ""
  def humanize(value), do: value |> to_string() |> humanize()

  # An initialism shouts wherever it falls; only the leading word takes the
  # capital. Tested against the token, never against an already-cased word.
  defp word(w, _position) when w in @initialisms, do: String.upcase(w)
  defp word(w, :lead), do: String.capitalize(w)
  defp word(w, :rest), do: w

  @doc """
  The one name for a durable output's stored kind: `"pull_request"` →
  `"Pull request"`, `"deployment"` → `"Deployment"`. The stored value, the
  filter parameter and the export column keep the token.
  """
  @spec output_kind(kind :: term()) :: String.t()
  def output_kind(kind), do: humanize(kind)

  @doc """
  An output kind counted in a sentence, lower case: `("pull_request", 1)` →
  `"pull request"`, `("commit", 3)` → `"commits"`.
  """
  @spec output_kind(kind :: term(), count :: integer()) :: String.t()
  def output_kind(kind, 1), do: kind |> output_kind() |> String.downcase()
  def output_kind(kind, _count), do: output_kind(kind, 1) <> "s"

  @doc """
  The names of the two things the product records as produced, which are
  different things and keep different names on every page.

  An `:output` is durable: a detector read it from a tool result, so it
  survives relabeling. A `:work_product` is the labeler's description of what
  a turn produced; it needs labeling, and a detector still proves it exists.
  """
  @spec produced(kind :: :output | :work_product) :: String.t()
  def produced(:output), do: "Outputs"
  def produced(:work_product), do: "Work products"

  @doc "One-line definition of `produced/1`'s names, for an (i)."
  @spec produced_definition(kind :: :output | :work_product) :: String.t()
  def produced_definition(:output),
    do: "Detected in a tool result by a detector; it survives relabeling."

  def produced_definition(:work_product),
    do: "What the labeler recorded a turn as producing; a detector still proves it exists."

  @doc """
  The reader-facing name of a prompt-cache miss class, as the labeler of cache
  truth stores it: `"cold_start"` → `"Cold start"`, `"ttl_expiry"` →
  `"TTL expiry"`, `"unknown"` → `"Cannot infer"`. The stored value, the filter
  parameter and the export column keep the token; a class this list does not
  know reads as its humanised token, a missing one as `—`.
  """
  @spec cache_class(class :: term()) :: String.t()
  def cache_class("hit"), do: "Hit"
  def cache_class("cold_start"), do: "Cold start"
  def cache_class("ttl_expiry"), do: "TTL expiry"
  def cache_class("prefix_change"), do: "Prefix change"
  def cache_class("uncached"), do: "Uncached"
  def cache_class("unknown"), do: "Cannot infer"
  def cache_class(nil), do: "—"
  def cache_class(class), do: humanize(class)

  @doc """
  The label for a value on an axis.

  `humanize/1` for the taxonomy axes, which name their values well. The
  composition buckets are the exception the seam exists for: the breakdown
  table has always printed `tool_defs` as "tool definitions", and a chip
  that said "Tool defs" for the same bucket would read as a different thing.
  """
  @spec label(axis :: axis() | nil, value :: term()) :: String.t()
  def label(:composition_bucket, value) when is_binary(value),
    do: Map.get(Composition.bucket_labels(), value, humanize(value))

  def label(:harness, value) when is_binary(value),
    do: Map.get(@harnesses, value, humanize(value))

  def label(:cost_basis, value) when is_binary(value) or is_nil(value),
    do: Map.get(@cost_bases, value, humanize(value))

  def label(_axis, value), do: humanize(value)

  # The one label for a category whose value is missing. A missing NUMBER is
  # `—`; this is only for rows, cells, legends and filter options that name a
  # group. The stored value, the filter parameter and the export column keep
  # their own tokens.
  @missing %{
    model: "Unknown model",
    backend: "Unknown backend",
    harness: "Unknown harness",
    tool: "Unknown tool",
    repository: "No repository",
    person: "Unattributed",
    owner: "No owner",
    project: "No project",
    workspace: "No workspace",
    key: "No key",
    workflow: "No workflow",
    purpose: "Unlabeled traffic",
    activity: "Unlabeled"
  }

  @typedoc "A dimension whose value can be missing."
  @type missing_dimension ::
          :model
          | :backend
          | :harness
          | :tool
          | :repository
          | :person
          | :owner
          | :project
          | :workspace
          | :key
          | :workflow
          | :purpose
          | :activity

  @doc """
  The one label for a missing dimension value, the same in every breakdown
  row, table cell, chart legend and filter option: `missing(:model)` →
  `"Unknown model"`, `missing(:person)` → `"Unattributed"`,
  `missing(:purpose)` → `"Unlabeled traffic"`.

  Category labels only: a missing number is `—`, and the stored value, the
  filter parameter and the export column keep their tokens.
  """
  @spec missing(dimension :: missing_dimension()) :: String.t()
  def missing(dimension), do: Map.fetch!(@missing, dimension)

  @doc """
  The reader's word for one priced line's stored meter name:
  `"input"` → `"Uncached input"`, `"cache_write_5m"` → `"Cache write, 5 min"`,
  `"web_search"` → `"Web search"`. An unknown meter is humanized and a
  missing one is `—`.
  """
  @spec usage_type_label(usage_type :: term()) :: String.t()
  def usage_type_label("input"), do: measure(:uncached_input)
  def usage_type_label("output"), do: measure(:output)
  def usage_type_label("cache_read"), do: measure(:cache_read)
  def usage_type_label("cache_write"), do: measure(:cache_write)
  def usage_type_label("cache_write_5m"), do: "#{measure(:cache_write)}, 5 min"
  def usage_type_label("cache_write_1h"), do: "#{measure(:cache_write)}, 1 hour"
  def usage_type_label("web_search"), do: "Web search"
  def usage_type_label(other) when is_binary(other), do: Phoenix.Naming.humanize(other)
  def usage_type_label(_missing), do: "—"

  @doc """
  The reader-facing name of a measure: `measure(:input)` → `"Input"`,
  `measure(:cache_read)` → `"Cache read"`, `measure(:ttft)` → `"TTFT"`.

  A list's time column is a measure too, named once per list kind:
  `measure(:time)` → `"Time"` for a list of events (requests, turns,
  findings, outputs), and `measure(:last_activity)` → `"Last activity"` for
  a list of things that keep happening (sessions, people, keys, skills, MCP
  servers). Not "When", "Started", "Last seen", "Last used" or "Observed".

  Names only, no formatting and no statistic: a caller qualifies a latency
  itself ("TTFT p50") and a token total carries its qualifier by choosing
  `:attributed_tokens` or `:billed_tokens`, never a bare "Tokens".
  """
  @spec measure(measure :: measure()) :: String.t()
  def measure(measure), do: Map.fetch!(@measures, measure)

  @doc """
  One line saying what a token or money measure contains, for an (i) beside
  its name: `measure_definition(:input)` → `"Uncached input plus cache reads
  and cache writes."`, `measure_definition(:saved)` → `"Money not paid,
  measured against the declared baseline; not an invoice."`. `nil` for a
  measure with no definition here (latency takes its caveats from the page
  that shows it).
  """
  @spec measure_definition(measure :: measure()) :: String.t() | nil
  def measure_definition(measure) when is_map_key(@measures, measure),
    do: Map.get(@measure_definitions, measure)

  # Data Explorer's entities and measures by their reader-facing names. The
  # schema name stays the option value, the stored spec, the URL, the typed
  # query and the export column; only what a reader sees is named here. A
  # value that is an atom is a `measure/1` key, so a measure the pages
  # already name keeps that one name.
  @query_entities %{
    "requests" => "Requests",
    "sessions" => "Sessions",
    "spend" => "Hourly spend",
    "turns" => "Turns",
    "keys" => "Keys",
    "projects" => "Projects",
    "agents" => "Agents",
    "tool_calls" => "Tool calls",
    "attributions" => "Attributions",
    "work_products" => "Work products",
    "outputs" => "Outputs",
    "principals" => "People",
    "org_units" => "Units",
    "runs" => "Runs",
    "spans" => "Spans",
    "outcomes" => "Outcomes",
    "artifacts" => "Artifacts",
    "feedback" => "Feedback",
    "prices" => "Prices"
  }

  @query_measures %{
    "cost_usd" => :cost,
    "saving_usd" => :saved,
    "baseline_cost_usd" => "Baseline cost",
    "total_input_tokens" => :input,
    "uncached_input_tokens" => :uncached_input,
    "cache_read_tokens" => :cache_read,
    "cache_write_tokens" => :cache_write,
    "output_tokens" => :output,
    "reasoning_tokens" => "Reasoning",
    "input_tokens" => "Provider-reported input",
    "ttft_ms" => :ttft,
    "duration_ms" => :duration,
    "duration_minutes" => :duration,
    "replay_tokens" => "Replayed tokens",
    "replay_cached_usd" => "Replay at cache-read price",
    "replay_overpay_usd" => "Replay overpay",
    "unused_tool_def_tokens" => "Unused tool definitions",
    "unused_tool_def_usd" => "Unused tool definitions cost",
    "interrupted_output_tokens" => "Interrupted output",
    "interrupted_output_usd" => "Interrupted output cost",
    "shape_tokens_saved" => "Tokens removed by compression",
    "shape_usd_saved" => "Saved by compression",
    "error_rate" => "Error rate",
    "request_count" => "Requests",
    "requests" => "Requests",
    "errors" => "Errors",
    "refused" => "Refused",
    "unpriced" => "Unpriced requests",
    "result_bytes" => "Result size",
    "block_bytes" => "Block size",
    "members" => "Members",
    "span_count" => "Spans",
    "value_number" => "Value",
    "score" => "Score",
    "usd_per_million" => "Price per 1M tokens"
  }

  # A measure an entity's own list shows differently under a similar name is
  # named for what it is, and says how it differs.
  @query_measure_overrides %{
    {"sessions", "tree_total_tokens"} => "Attributed tokens, whole tree",
    {"turns", "attributed_tokens"} => "Opening request, attributed tokens",
    {"turns", "request_cost_usd"} => "Opening request cost",
    {"attributions", "tokens"} => :attributed_tokens
  }

  @query_measure_definitions %{
    {"sessions", "tree_total_tokens"} =>
      "Tokens attributed across the session and its subagents; the Sessions list shows Input → Output and Cost instead.",
    {"turns", "attributed_tokens"} =>
      "Tokens attributed to the one request that opened the turn; the Turns list counts every request serving the turn.",
    {"turns", "request_cost_usd"} =>
      "What the one request that opened the turn cost; the Turns list's Cost covers every request serving the turn."
  }

  # A total of these is Spend: money paid by a population of requests.
  @query_spend ~w(cost_usd)

  @query_statistics %{
    "avg" => "mean",
    "min" => "min",
    "max" => "max",
    "p50" => "p50",
    "p95" => "p95",
    "p99" => "p99"
  }

  @query_aggregations %{
    "count" => "count",
    "sum" => "total",
    "avg" => "mean",
    "min" => "min",
    "max" => "max",
    "p50" => "p50",
    "p95" => "p95",
    "p99" => "p99",
    "error_rate" => "rate"
  }

  @query_grains %{"auto" => "time"}

  @doc """
  A Data Explorer entity by its reader-facing name: `query_entity(:requests)`
  → `"Requests"`, `query_entity(:tool_calls)` → `"Tool calls"`. The schema
  name stays the picker's value and the stored spec's `from`.
  """
  @spec query_entity(entity :: atom() | String.t()) :: String.t()
  def query_entity(entity),
    do: Map.get_lazy(@query_entities, to_string(entity), fn -> humanize(entity) end)

  @doc """
  A Data Explorer measure by its reader-facing name: `query_measure(:requests,
  :total_input_tokens)` → `"Input"`, `query_measure(:requests, :ttft_ms)` →
  `"TTFT"`. A measure whose figure differs from what the entity's own list
  shows under a similar name reads as what it is: `query_measure(:turns,
  :request_cost_usd)` → `"Opening request cost"`.
  """
  @spec query_measure(entity :: atom() | String.t(), measure :: atom() | String.t()) ::
          String.t()
  def query_measure(entity, measure) do
    name = to_string(measure)

    case Map.get(@query_measure_overrides, {to_string(entity), name}) ||
           Map.get(@query_measures, name) do
      nil -> humanize(name)
      term when is_atom(term) -> measure(term)
      label -> label
    end
  end

  @doc """
  One line for the picker beside a Data Explorer measure whose figure
  differs from what the entity's own list shows under a similar name
  (`query_measure(:turns, :request_cost_usd)` → `"Opening request cost"`):
  what it covers and how the list differs. `nil` for any other measure,
  whose catalogue description stands.
  """
  @spec query_measure_definition(
          entity :: atom() | String.t(),
          measure :: atom() | String.t()
        ) :: String.t() | nil
  def query_measure_definition(entity, measure),
    do: Map.get(@query_measure_definitions, {to_string(entity), to_string(measure)})

  @doc """
  An aggregate of a Data Explorer measure as a column, tile or chart names it:
  the measure, then its statistic. A total of request cost is `"Spend"`; a
  total of anything else is the measure's own name (`"Input"`); a percentile
  or mean carries its statistic (`"TTFT p95"`, `"Cost mean"`); a count is the
  entity's rows (`"Requests"`).
  """
  @spec query_aggregate(
          entity :: atom() | String.t(),
          agg :: atom() | String.t(),
          measure :: atom() | String.t() | nil
        ) :: String.t()
  def query_aggregate(entity, agg, measure) do
    case {to_string(agg), measure && to_string(measure)} do
      {"count", _measure} -> query_count(entity)
      {"error_rate", _measure} -> "Error rate"
      {_agg, nil} -> query_count(entity)
      {"sum", name} when name in @query_spend -> measure(:spend)
      {"sum", name} -> query_measure(entity, name)
      {stat, name} -> "#{query_measure(entity, name)} #{Map.get(@query_statistics, stat, stat)}"
    end
  end

  @doc """
  An aggregation by the word its picker shows: `"sum"` → `"total"`, `"avg"`
  → `"mean"`, a percentile as itself. The value stays the schema's.
  """
  @spec query_aggregation(agg :: atom() | String.t()) :: String.t()
  def query_aggregation(agg), do: Map.get(@query_aggregations, to_string(agg), to_string(agg))

  @doc """
  A Data Explorer dimension by the label the query model declares for it
  (`"Model"`, `"Session · Archetype"`), or `measure(:time)` for a time bucket.
  """
  @spec query_dimension(entity :: atom() | String.t(), name :: atom() | String.t()) ::
          String.t()
  def query_dimension(_entity, name) when name in [:time, "time"], do: measure(:time)

  def query_dimension(entity, name) do
    with entity when is_atom(entity) <- query_entity_atom(entity),
         %Model.Field{label: label} <- Model.resolve_field(entity, to_string(name)) do
      label
    else
      _unknown -> humanize(name)
    end
  end

  @doc """
  A result column's header: the dimension's label, `measure(:time)` for a
  time bucket, the aggregate's name for a measure (`query_aggregate/3`), and
  `"Unpriced"` for the count of unpriced rows beside a money column. `spec`
  is the question's `from`, `aggregate` and `group_by`; the column keeps its
  schema `name` for sorting, exports and links.
  """
  @spec query_column(spec :: map(), column :: map()) :: String.t()
  def query_column(_spec, %{kind: :time}), do: measure(:time)
  def query_column(_spec, %{coverage: _covered}), do: "Unpriced"

  def query_column(%{from: entity}, %{kind: :dimension, field: field}) when not is_nil(field),
    do: query_dimension(entity, field)

  def query_column(_spec, %{kind: :dimension, name: name}), do: humanize(name)

  def query_column(%{from: entity} = spec, %{kind: :measure, name: name}) do
    case Enum.find(Map.get(spec, :aggregate, []), &(&1.as == name)) do
      %{agg: agg, measure: measure} -> query_aggregate(entity, agg, measure)
      nil when name == "count" -> query_count(entity)
      nil -> query_measure(entity, name)
    end
  end

  @doc """
  A question in words, as its answer's title and its chart's accessible name
  read: `"Spend and requests by model"`, `"TTFT p95 by day"`, `"Tool calls"`.
  """
  @spec query_title(spec :: map()) :: String.t()
  def query_title(%{from: entity} = spec) do
    measures =
      case Map.get(spec, :aggregate, []) do
        [] -> query_entity(entity)
        aggs -> aggs |> Enum.map(&query_aggregate(entity, &1.agg, &1.measure)) |> join_names()
      end

    case Enum.map(Map.get(spec, :group_by, []), &query_group(entity, &1)) do
      [] -> measures
      dims -> measures <> " by " <> (dims |> Enum.map(&lower_name/1) |> join_names())
    end
  end

  defp query_group(_entity, {:time, grain}),
    do: Map.get(@query_grains, to_string(grain), to_string(grain))

  defp query_group(entity, name), do: query_dimension(entity, name)

  defp query_count("spend"), do: "Rollup rows"
  defp query_count(:spend), do: "Rollup rows"
  defp query_count(entity), do: query_entity(entity)

  defp query_entity_atom(entity) when is_atom(entity), do: entity

  defp query_entity_atom(entity),
    do: Enum.find(Model.entities(), &(Atom.to_string(&1) == entity))

  # "Spend", "Spend and requests", "Spend, requests and TTFT p95": every name
  # after the first (all of them, for a "by" clause) reads in lower case, but
  # an initialism ("TTFT", "MCP") keeps its capitals.
  defp join_names([one]), do: one

  defp join_names([first | rest]) do
    words = [first | Enum.map(rest, &lower_name/1)]
    Enum.join(Enum.drop(words, -1), ", ") <> " and " <> List.last(words)
  end

  defp lower_name(name) do
    name
    |> String.split(" ")
    |> Enum.map_join(" ", fn word ->
      if word == String.upcase(word), do: word, else: String.downcase(word)
    end)
  end

  @doc """
  How a settled request's cost was arrived at, read from the whole row
  rather than its `cost_basis` alone. Price-table pricing records no basis,
  and neither does a request no price matched, so the stored token cannot
  tell an override-priced request from an unpriced one; its provenance and
  `unpriced` flag can.
  """
  @spec cost_basis_label(request :: map()) :: String.t()
  def cost_basis_label(%{cost_basis: basis}) when is_binary(basis), do: label(:cost_basis, basis)
  def cost_basis_label(%{unpriced: true}), do: "No price matched"
  def cost_basis_label(%{cost_provenance: provenance}), do: provenance_basis(provenance)
  def cost_basis_label(_request), do: label(:cost_basis, nil)

  defp provenance_basis("override"), do: "Override price"
  defp provenance_basis("negotiated"), do: "Negotiated price"
  defp provenance_basis("amortized"), do: "Amortized price row"
  defp provenance_basis("mixed"), do: "Price table, several sources"
  defp provenance_basis("local_default"), do: "$0.00 local default, before the pricing policy"
  defp provenance_basis(_catalog), do: "Catalogue price"

  @doc """
  What a value means on an axis, or `nil` when the axis defines no such
  value. The text is the taxonomy's own definition, unedited.
  """
  @spec definition(axis :: axis() | nil, value :: term()) :: String.t() | nil
  def definition(nil, _value), do: nil
  def definition(_axis, value) when not is_binary(value), do: nil
  def definition(_axis, "unknown"), do: @unknown_definition
  def definition(axis, value) when axis in @defined, do: Map.get(definitions(axis), value)
  def definition(:request_class, value), do: Map.get(@request_classes, value)
  def definition(:request_outcome, value), do: Map.get(@request_outcomes, value)
  def definition(_axis, _value), do: nil

  @doc """
  Every value of an axis as `{label, definition}`, in the axis's own order —
  the glossary a filter control opens. `[]` for anything with no definitions,
  which is how a control decides whether to offer the button at all.
  """
  @spec glossary(axis :: axis() | nil) :: [{String.t(), String.t()}]
  def glossary(axis) when axis in @defined do
    axis
    |> entries()
    |> Enum.map(&{humanize(&1.name), &1.definition})
  end

  def glossary(:request_outcome) do
    Enum.map(RequestOutcome.values(), &{humanize(&1), Map.fetch!(@request_outcomes, &1)})
  end

  def glossary(_axis), do: []

  @doc """
  The axis a field's values live on, or `nil` when the field names none.

  Read from the field's declared option source rather than its name: the
  `:kind` of a work product and the `:kind` of a durable output are
  different closed lists, and the source is what tells them apart.
  """
  @spec axis(field :: Model.Field.t()) :: axis() | nil
  def axis(%Model.Field{options: {:mfa, {module, function, _args}}}),
    do: axis_for(module, function)

  def axis(%Model.Field{}), do: nil

  defp axis_for(module, function) do
    cond do
      module == Taxonomy -> taxonomy_axis(function)
      module == Composition and function == :bucket_keys -> :composition_bucket
      module == RequestOutcome and function == :values -> :request_outcome
      module == Harness and function == :names -> :harness
      true -> nil
    end
  end

  defp taxonomy_axis(:activity_names), do: :activity
  defp taxonomy_axis(:domain_names), do: :domain
  defp taxonomy_axis(:archetype_names), do: :archetype
  defp taxonomy_axis(:outcome_names), do: :outcome
  defp taxonomy_axis(:kind_names), do: :work_product_kind
  defp taxonomy_axis(_other), do: nil

  defp definitions(axis), do: Map.new(entries(axis), &{&1.name, &1.definition})

  defp entries(:activity), do: Taxonomy.activities()
  defp entries(:domain), do: Taxonomy.domains()
  defp entries(:archetype), do: Taxonomy.archetypes()
  defp entries(:outcome), do: Taxonomy.outcomes()
  defp entries(:work_product_kind), do: Taxonomy.work_product_kinds()
end
