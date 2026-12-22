defmodule Ixway.Gateway.Routing.Capability do
  @moduledoc """
  Gates an intent's declared order by benchmark evidence (ADR-0084 decision 7).

  It does **not** rank on score. For every candidate it reads one ETS entry —
  `{target.model, task_class, complexity_level}` in
  `Ixway.Gateway.CapabilityScores` — and asks a yes/no question: is this model
  at or above the floor for this kind of work? The candidates the evidence
  calls adequate keep the operator's declared order and go first; the rest
  follow in declared order.

  That shape is deliberate and it is what makes the strategy safe to enforce.
  An operator's target list is already their cost ordering — the API guide's
  worked example leads with the cheap tier — so "the cheapest declared target
  the evidence calls adequate" is what the ranking dispatches, and a turn on
  which only the frontier tier clears the floor is an escalation the *table*
  caused, traceable to the rows behind it. Ranking on the score instead would
  put the most expensive adequate model first on every turn, which is a
  ranking nobody asked for.

  ## Three ways it stands aside

    * **A candidate with no score at all** — `:fallback`. The table cannot
      speak for this pool, and ordering the candidates it *can* speak for
      around the one it cannot is a silent downgrade of the unknown. This is
      the common case on a fresh deployment and after a model release.
    * **The ETS table is absent or empty** — `:fallback`, by the same path:
      every candidate is unscored.
    * **Every candidate below the floor** — this one *ranks*, in declared
      order, with `verdict: :none_adequate`. Declared order is already the
      answer, and recording the verdict is what tells an operator their floor
      is above their whole pool rather than that the strategy never ran.

  ### The tradeoff in the first two

  `rank/3` can only return a bare `:fallback` — the reason is not part of the
  contract — so the router records `reason: :declined` and the specific
  reason (`unscored_candidate` versus `no_table`) is *not* on the decision.
  `mix ixway.routing.eval` and `mix ixway.audit` therefore see one declined
  bucket rather than two — and the evaluator files a `replay/4` that declined
  under `not_replayable`, beside `External`'s, which on a pool with one
  unscored model is literally true: no ranking could be derived from the
  record and the table together. That is accepted rather than worked around: the
  alternative is returning `{:ranked, declared_order, replay}` with the reason
  in `feature_values`, which would stamp `reason: :strategy` on a decision the
  strategy explicitly declined to make, and ADR-0081 decision 4 makes that
  stamp mean something. A declined decision that dispatches declared order is
  the honest record; the unscored models themselves are listed by
  `mix ixway.capabilities.propose`, which is where an operator goes to fix it.

  ## Options

    * `task_class` — **required**, one of the six *work* classes. Passing
      `instruction_following` is refused at intent load: it is the property
      that decides whether an answer applies cleanly at all, a gate rather
      than a kind of work, and ranking on it would put a model that formats
      well ahead of one that fixes bugs.
    * `complexity_level` — `:trivial | :routine | :involved | :deep`, default
      `:routine`.
    * `min_score_pct` — `0.0..1.0`, default `0.5`, the cohort median.
    * `min_confidence` — `:unknown | :low | :medium | :high`, default `:low`.

  ## The level is static, and that is a real limit

  It is declared on the intent and is the same for every request the intent
  serves. Nothing on the request path estimates a turn's complexity, and
  calibrating an estimator against SWE-bench's difficulty bands is separate
  work, not a side effect of this strategy. An intent that serves a mix of
  trivial and deep turns is being gated at whichever level the operator
  picked for all of them.

  Related: a lookup at a level the table has no row for falls back to the
  publisher's `unstratified` aggregate with `stratified: false` and one notch
  less confidence, which is why `min_confidence` is worth setting on an intent
  that cares about the difference.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.CapabilityScores

  @version "capability@1"

  # Restated here rather than read from `Ixway.Capabilities.work_classes/0`,
  # on purpose. This module lives under `Ixway.Gateway.*` and every iron rule
  # applies to it; `Ixway.Capabilities` is a Postgres reader, and a request-path
  # module reaching it — even for a list of atoms — is the shape `.reach.exs`
  # exists to refuse. `Ixway.Gateway.Routing.CapabilityTest` asserts the two
  # lists agree, so they cannot drift silently.
  @work_classes [
    :code_synthesis,
    :code_repair,
    :code_edit,
    :agentic_tool_use,
    :reasoning_analysis,
    :prose_docs
  ]

  # Stored as a class, consumed as a gate. Named so the refusal can say why.
  @cross_cutting :instruction_following

  @levels [:trivial, :routine, :involved, :deep]

  @default_level :routine
  @default_min_score_pct 0.5
  @default_min_confidence :low

  @known_opts [:task_class, :complexity_level, :min_score_pct, :min_confidence]

  @doc "The identity this strategy stamps on every replay it records."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The complexity levels an intent may declare. `unstratified` is not one."
  @spec levels() :: [atom()]
  def levels, do: @levels

  @doc "The six work classes an intent may rank on. `instruction_following` is not one."
  @spec work_classes() :: [atom()]
  def work_classes, do: @work_classes

  @impl true
  def options do
    [
      %{
        key: :task_class,
        label: "Kind of work",
        type: {:enum, Enum.map(@work_classes, &{humanize(&1), Atom.to_string(&1)})},
        default: nil,
        required: true
      },
      %{
        key: :complexity_level,
        label: "Complexity",
        type: {:enum, Enum.map(@levels, &{humanize(&1), Atom.to_string(&1)})},
        default: Atom.to_string(@default_level)
      },
      %{
        key: :min_score_pct,
        label: "Minimum score percentile",
        type: {:number, 0, 1},
        default: @default_min_score_pct
      },
      %{
        key: :min_confidence,
        label: "Minimum confidence",
        type:
          {:enum,
           Enum.map(CapabilityScores.confidence_order(), &{humanize(&1), Atom.to_string(&1)})},
        default: Atom.to_string(@default_min_confidence)
      }
    ]
  end

  @impl true
  @spec validate_opts(keyword()) :: :ok | {:error, String.t()}
  def validate_opts(opts) when is_list(opts) do
    with :ok <- known_keys(opts),
         {:ok, _class} <- task_class_opt(opts),
         {:ok, _level} <- level_opt(opts),
         {:ok, _floor} <- min_score_opt(opts),
         {:ok, _confidence} <- min_confidence_opt(opts) do
      :ok
    end
  end

  def validate_opts(opts), do: {:error, "expected a keyword list, got #{inspect(opts)}"}

  @impl true
  def rank(_context, candidates, opts) do
    with {:ok, class} <- task_class_opt(opts),
         {:ok, level} <- level_opt(opts),
         {:ok, floor} <- min_score_opt(opts),
         {:ok, min_confidence} <- min_confidence_opt(opts),
         {:ok, scored} <- score_all(candidates, class, level) do
      decide(scored, class, level, floor, min_confidence)
    else
      _unscored_or_misconfigured -> :fallback
    end
  end

  @impl true
  def replay(recorded, _context, candidates, opts) do
    features = Map.get(recorded, "feature_values") || %{}

    # The evaluator's opts win; what the record supplies fills the gaps. A
    # decision some other strategy ranked carries neither field — the
    # evaluator hands an empty map for it — and injecting `nil` there made
    # `rank/3` refuse its own options and every such decision read as
    # `not_replayable`: a Stage-ranked window replayed 0 of 1312 decisions.
    replayed =
      Enum.reduce([:task_class, :complexity_level], opts, fn key, acc ->
        case recorded_atom(features, Atom.to_string(key)) do
          nil -> acc
          value -> Keyword.put_new(acc, key, value)
        end
      end)

    rank(nil, candidates, replayed)
  end

  # The recorded map is JSON round-tripped, so a class the strategy wrote as
  # an atom comes back a string. `String.to_existing_atom/1` is safe here
  # because the vocabularies are module attributes in this VM — but only the
  # vocabularies: an unrecognized value stays nil, and `rank/3` then falls
  # back rather than replaying a decision it cannot reconstruct.
  defp recorded_atom(features, key) do
    value = to_string(Map.get(features, key) || "")

    Enum.find(@levels ++ @work_classes ++ [@cross_cutting], &(Atom.to_string(&1) == value))
  end

  # One ETS read per candidate, and `:error` the moment one has no score:
  # the table cannot speak for a pool it does not cover.
  defp score_all(candidates, class, level) do
    Enum.reduce_while(candidates, {:ok, []}, fn target, {:ok, acc} ->
      case CapabilityScores.lookup(target.model, class, level) do
        {:ok, score} -> {:cont, {:ok, [{target, score} | acc]}}
        :none -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, scored} -> {:ok, Enum.reverse(scored)}
      :error -> :error
    end
  end

  defp decide(scored, class, level, floor, min_confidence) do
    {adequate, inadequate} =
      Enum.split_with(scored, fn {_target, score} ->
        score.score >= floor and
          confidence_rank(score.confidence) >= confidence_rank(min_confidence)
      end)

    ordered = Enum.map(adequate, &elem(&1, 0)) ++ Enum.map(inadequate, &elem(&1, 0))
    verdict = if adequate == [], do: :none_adequate, else: :adequate_first

    {:ranked, ordered,
     replay_map(scored, adequate, inadequate, class, level, floor, min_confidence, verdict)}
  end

  defp replay_map(scored, adequate, inadequate, class, level, floor, min_confidence, verdict) do
    %{
      strategy: "capability",
      version: @version,
      feature_values: %{
        task_class: class,
        complexity_level: level,
        min_score_pct: floor,
        min_confidence: min_confidence,
        adequate: Enum.map(adequate, &key/1),
        inadequate: Enum.map(inadequate, &key/1),
        # Every candidate's level was read the same way, so one flag is the
        # whole answer: false means at least one score came from the
        # publisher's `unstratified` aggregate rather than from this level.
        stratified: Enum.all?(scored, fn {_target, score} -> score.stratified end),
        as_of: as_of(scored)
      },
      scores: Enum.map(scored, fn {target, score} -> %{target: target, score: score.score} end),
      verdict: verdict,
      fallback: nil
    }
  end

  defp key({target, _score}), do: target.backend <> ":" <> target.model

  # The oldest input behind any candidate's score: the pool is only as current
  # as its stalest member, and a replay that reported the newest would hide
  # exactly the model whose rows predate a release.
  defp as_of(scored) do
    scored
    |> Enum.map(fn {_target, score} -> score.as_of end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      stamps -> stamps |> Enum.min(DateTime) |> DateTime.to_iso8601()
    end
  end

  defp confidence_rank(confidence) do
    Enum.find_index(CapabilityScores.confidence_order(), &(&1 == confidence)) || 0
  end

  ## Options

  defp known_keys(opts) do
    case Enum.reject(Keyword.keys(opts), &(&1 in @known_opts)) do
      [] -> :ok
      unknown -> {:error, "unknown option(s) #{inspect(unknown)}"}
    end
  end

  defp task_class_opt(opts) do
    case Keyword.get(opts, :task_class) do
      nil -> {:error, "task_class is required, one of #{inspect(@work_classes)}"}
      class -> validate_class(class, to_string(class))
    end
  end

  defp validate_class(_class, "instruction_following") do
    {:error,
     "instruction_following is a gate, not a kind of work: it decides whether an answer " <>
       "applies cleanly, and ranking on it would order a model that formats well ahead " <>
       "of one that fixes bugs. Pick one of #{inspect(@work_classes)}."}
  end

  defp validate_class(class, name) do
    case Enum.find(@work_classes, &(Atom.to_string(&1) == name)) do
      nil ->
        {:error, "task_class must be one of #{inspect(@work_classes)}, got #{inspect(class)}"}

      found ->
        {:ok, found}
    end
  end

  # A stored topology round-trips an enum as a string, the way `Stage`'s
  # picker does, so both spellings resolve here and are normalized once.
  defp level_opt(opts) do
    level = Keyword.get(opts, :complexity_level, @default_level)

    case Enum.find(@levels, &(Atom.to_string(&1) == to_string(level))) do
      nil ->
        {:error, "complexity_level must be one of #{inspect(@levels)}, got #{inspect(level)}"}

      found ->
        {:ok, found}
    end
  end

  defp min_score_opt(opts) do
    case Keyword.get(opts, :min_score_pct, @default_min_score_pct) do
      value when is_number(value) and value >= 0 and value <= 1 ->
        {:ok, value * 1.0}

      other ->
        {:error, "min_score_pct must be a number in 0.0..1.0, got #{inspect(other)}"}
    end
  end

  defp min_confidence_opt(opts) do
    order = CapabilityScores.confidence_order()

    case Keyword.get(opts, :min_confidence, @default_min_confidence) do
      confidence when confidence in [:unknown, :low, :medium, :high] ->
        {:ok, confidence}

      confidence ->
        case Enum.find(order, &(Atom.to_string(&1) == to_string(confidence))) do
          nil ->
            {:error,
             "min_confidence must be one of #{inspect(order)}, got #{inspect(confidence)}"}

          found ->
            {:ok, found}
        end
    end
  end

  defp humanize(atom),
    do: atom |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
end
