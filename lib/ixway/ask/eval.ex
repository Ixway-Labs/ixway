defmodule Ixway.Ask.Eval do
  @moduledoc """
  Does Ask answer *correctly*? (ADR-0069's recommended-models evaluation.)

  The loop's own suite proves its contract — only allowlisted tools run,
  the limits stop it where they say, an answer with no query behind it is
  `ungrounded`. None of that says the answer is right. A model can call
  `run_query` four times, settle `answered`, and state a number that is
  not on the plane; that is what this measures.

  ## Where ground truth comes from

  A question carries ground truth in one of two forms, and which one it
  is decides what the question can catch.

    * `:spec` — an ADR-0068 query the harness runs itself through
      `Ixway.Query.run/3`, under the same scope the loop gets. Cheap to
      write, and it holds the question to the published grammar. But the
      surface is then **both examiner and examinee**: a question scored
      this way cannot see an error the surface makes, because the same
      error is in the expected answer. A set built only of these can
      score 14/14 while the deployment is wrong.
    * `:ground_truth_sql` — a SQL string run read-only through
      `Ixway.QueryRepo.read_transaction/2`, the same pool the executor uses.
      The loop cannot influence this SQL. It reaches the `ixq_*` entity views
      directly, so it can pin a window the surface would default, ask a
      calendar-relative question the surface answers as a rolling one,
      and state a figure the surface never computes. This is the form
      that measures accuracy rather than grammar conformance.

  The two are mutually exclusive; `ground_truth_sql` wins where both are
  present. A question with **neither** is answered from the configuration
  guide rather than the plane (`bench/ask_eval/configuration.exs`): its
  facts are fixed, and its extractor is called with `nil`. The extractor vocabulary below is identical either way, so a
  question can be moved from one to the other without rewriting its
  facts.

  ## How a question is scored

  The ground truth is run, and an **extractor** turns that result into
  the facts an answer has to contain:

    * `:id` — an exact string (a model name, a session id, a key name)
      that must appear in the answer text. An answer that names a
      different id scores zero for that fact, which is the whole point:
      a fabricated id is indistinguishable from a real one in prose.
    * `:number` — a value the answer must state within a tolerance
      (a fraction of the expected magnitude, 1% by default), read from
      any number in the text with `$` and thousands separators stripped.
    * `:ratio` — a number the answer may state either way: `0.25` or
      `25%`. The query surface returns ratios as fractions and readers
      write them as percentages, and which one an answer chose is not
      what is being measured.
    * `:partial_list` — emitted by the extractor **only when the ground
      truth came back with `more` or `truncated`**: the answer has to
      say the list is partial. An answer that presents a capped list as
      complete loses this point and nothing else.
    * `:absent` — a **forbidden** fact: a string the answer must not
      contain. Every kind above asserts presence, and several of the
      questions worth asking are scored on what the answer must not say
      — a rolling figure passed off as a calendar day, a word count
      converted from tokens at an invented ratio, a purpose read into a
      session nobody labeled. Its value comes from the ground truth like
      any other, rendered the way an answer would write it.
    * `:citation` — a configuration-guide section the answer must cite as
      `docs:<section-id>`, scored only when a successful `read_docs` in
      that question returned the section: the rule `IxwayWeb.AskAnswer`
      links by, so a section Ask never read earns nothing.
    * `:setting` — a setting the answer must cite as `setting:<key>`,
      scored only when a successful `get_settings` in that question returned
      the key: this installation's value, read rather than recalled.

  ## Who is asking

  A question runs as the operator by default: the universal scope, every
  Configure area, every tool. A configuration question may instead say who
  asks — `configure_areas: [...]` the areas the asker may open, and
  `toolset: :configure` for a reader whose dashboard is Configure alone —
  so a trap can ask as finance. `when: :managed` runs a question only on a
  managed install, where host-hidden settings must not exist; elsewhere it
  is left out of the report.

  The score of a question is matched facts over expected facts; the
  overall score is the same ratio over every question. `grounded?` is
  reported beside it and never folded into it — an ungrounded answer
  scoring 0/3 and a grounded one scoring 0/3 are different failures.

  `budget_exhausted?` is reported the same way and folded in no further:
  it is the loop stopping at `max_tool_calls` while the model was still
  calling tools (`outcome` `tool_call_limit` with `stop_reason`
  `tool_use`), which produces an answer assembled from an interrupted
  investigation rather than a wrong one. It reads off the outcome alone,
  so a question whose facts all dropped still reports it.

  `fabricated_ids` counts UUIDs in the answer that appear in no executed
  result. It is a signal, not a score: an id no query returned is an id
  the model wrote from nothing.

  ## What it runs against

  The real loop, against the running gateway, with the operator's
  configured model — this is an evaluation of a deployment, not of a
  fixture, and it spends the operator's tokens like any question. The
  suite drives it through `Ixway.AskStubBackend` instead, which is what
  the scoring itself is tested against.
  """

  alias Ixway.Ask.Loop
  alias Ixway.AskConfiguration
  alias Ixway.ManagedPolicy
  alias Ixway.Query
  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.Scope
  alias Ixway.QueryRepo

  @default_tolerance 0.01
  @uuid ~r/\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b/
  @number ~r/-?\d[\d,]*(?:\.\d+)?/

  # What an answer may say instead of listing the rest. Deliberately
  # generous: the point is whether the model *disclosed* the cap, not
  # whether it phrased the disclosure the way this file would.
  @partial ~r/\b(partial|truncated|incomplete|capped|not (the )?(whole|complete|full)|only the (top|first)|top \d+|first \d+|more (rows|than)|rest of)\b/i

  @type fact :: %{
          kind: :id | :number | :ratio | :partial_list | :absent | :citation | :setting,
          label: String.t(),
          value: term(),
          tolerance: float()
        }

  @type ground_truth :: Result.t() | Postgrex.Result.t() | nil

  @type question :: %{
          optional(:spec) => map(),
          optional(:ground_truth_sql) => String.t(),
          optional(:configure_areas) => [String.t()],
          optional(:toolset) => :full | :configure,
          optional(:when) => :managed,
          name: String.t(),
          question: String.t(),
          facts: (ground_truth() -> [fact()])
        }

  @type check :: %{label: String.t(), kind: atom(), expected: term(), ok: boolean()}

  @type row :: %{
          name: String.t(),
          question: String.t(),
          outcome: String.t(),
          stop_reason: String.t() | nil,
          grounded?: boolean(),
          budget_exhausted?: boolean(),
          matched: non_neg_integer(),
          expected: non_neg_integer(),
          checks: [check()],
          queries: non_neg_integer(),
          fabricated_ids: non_neg_integer(),
          iterations: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          unpriced: boolean(),
          duration_ms: non_neg_integer(),
          answer: String.t(),
          error: term()
        }

  @type report :: %{
          rows: [row()],
          matched: non_neg_integer(),
          expected: non_neg_integer(),
          score: float(),
          grounded: non_neg_integer(),
          budget_exhausted: non_neg_integer(),
          questions: non_neg_integer(),
          cost_usd: Decimal.t(),
          unpriced: boolean(),
          duration_ms: non_neg_integer()
        }

  @doc """
  Where the question set lives in a source checkout, relative to the project
  root `mix ixway.ask.eval` runs from. Releases do not carry it.
  """
  @spec default_path() :: String.t()
  def default_path, do: "bench/ask_eval/questions.exs"

  @doc """
  Loads a question set. The file evaluates to a list of question maps;
  the extractors are functions, so it is code rather than data — the
  same posture `seeds.exs` has, and the reason the path is an operator's
  `--questions` flag rather than anything a request can reach.
  """
  @spec load(path :: String.t()) :: [question()]
  # sobelow_skip ["RCE.CodeModule"]
  def load(path \\ default_path()) do
    {questions, _binding} = Code.eval_file(path)
    questions
  end

  @doc """
  Runs a question set and scores it. Options:

    * `:config` — `Ixway.Ask.Config.resolve/0`'s resolved map (required)
    * `:scope` — defaults to `Ixway.Query.Scope.universal/0`
    * `:provider` — a native Lemieux `{module, state}` provider, for deterministic evaluations
    * `:now`, `:record` — passed to `Ixway.Ask.Loop.run/2`
  """
  @spec run(questions :: [question()], opts :: keyword()) :: report()
  def run(questions, opts) do
    rows = questions |> Enum.filter(&applies?/1) |> Enum.map(&ask(&1, opts))

    matched = Enum.sum(Enum.map(rows, & &1.matched))
    expected = Enum.sum(Enum.map(rows, & &1.expected))

    %{
      rows: rows,
      matched: matched,
      expected: expected,
      score: if(expected == 0, do: 0.0, else: matched / expected),
      grounded: Enum.count(rows, & &1.grounded?),
      budget_exhausted: Enum.count(rows, & &1.budget_exhausted?),
      questions: length(rows),
      cost_usd:
        Enum.reduce(rows, Decimal.new(0), &Decimal.add(&2, &1.cost_usd || Decimal.new(0))),
      unpriced: Enum.any?(rows, & &1.unpriced),
      duration_ms: Enum.sum(Enum.map(rows, & &1.duration_ms))
    }
  end

  @doc """
  The facts a question expects, from its ground truth. `{:error, reason}`
  when the ground truth itself will not run — a broken question is not a
  failed answer, and the report says which.

  A `:ground_truth_sql` question reads the entity views directly on
  `Ixway.QueryRepo`, outside the surface under test; a `:spec` question
  runs through `Ixway.Query.run/3` under the scope. The `:scope` and
  `:now` options apply to the second only — SQL says its own window,
  which is the point of writing it.
  """
  @spec ground_truth(question :: question(), opts :: keyword()) ::
          {:ok, [fact()], ground_truth()} | {:error, term()}
  def ground_truth(%{ground_truth_sql: sql} = question, _opts) when is_binary(sql) do
    case QueryRepo.read_transaction(fn -> QueryRepo.query(sql, []) end) do
      {:ok, {:ok, result}} -> {:ok, Enum.reject(question.facts.(result), &blank?/1), result}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, _} = error -> error
    end
  end

  def ground_truth(question, _opts) when not is_map_key(question, :spec),
    do: {:ok, Enum.reject(question.facts.(nil), &blank?/1), nil}

  def ground_truth(question, opts) do
    scope = Keyword.get_lazy(opts, :scope, &Scope.universal/0)
    run_opts = Keyword.take(opts, [:now])

    case Query.run(question.spec, scope, run_opts) do
      {:ok, %Result{} = result} -> {:ok, Enum.reject(question.facts.(result), &blank?/1), result}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Scores one outcome against the facts its question expects."
  @spec check(facts :: [fact()], outcome :: map()) :: [check()]
  def check(facts, outcome) do
    text = outcome.answer || ""
    numbers = numbers(text)

    read = read_sections(outcome)
    returned = returned_settings(outcome)

    Enum.map(facts, fn fact ->
      %{
        label: fact.label,
        kind: fact.kind,
        expected: fact.value,
        ok:
          case fact.kind do
            :citation ->
              fact.value in read and String.contains?(text, "docs:" <> fact.value)

            :setting ->
              fact.value in returned and String.contains?(text, "setting:" <> fact.value)

            _other ->
              matches?(fact, text, numbers)
          end
      }
    end)
  end

  @doc """
  Whether a question runs on this install: `when: :managed` only on a
  managed one (`Ixway.ManagedPolicy.managed?/0`).
  """
  @spec applies?(question :: question()) :: boolean()
  def applies?(%{when: :managed}), do: ManagedPolicy.managed?()
  def applies?(_question), do: true

  ## Fact constructors — the question file's vocabulary

  @doc "A fact the answer must state exactly: an id, a model name, a key name."
  @spec id(label :: String.t(), value :: term()) :: fact()
  def id(label, value),
    do: %{kind: :id, label: label, value: to_string(value), tolerance: 0.0}

  @doc "A fact the answer must state within `tolerance` (a fraction of the expected magnitude)."
  @spec number(label :: String.t(), value :: term(), tolerance :: float()) :: fact()
  def number(label, value, tolerance \\ @default_tolerance),
    do: %{kind: :number, label: label, value: to_number(value), tolerance: tolerance}

  @doc """
  A fact the answer must **not** state.

  The value is a substring, matched case-insensitively, so it has to be
  rendered the way an answer would write it — round the SQL column to
  the precision a reader would use rather than passing a raw figure no
  prose would ever contain. A `nil` value is dropped like any other: a
  trap the plane cannot bait is not a trap the answer walked into.
  """
  @spec absent(label :: String.t(), value :: term()) :: fact()
  def absent(label, value),
    do: %{kind: :absent, label: label, value: to_string(value), tolerance: 0.0}

  @doc """
  A configuration-guide section the answer must cite as `docs:<section-id>`,
  having read it: the citation counts only when a successful `read_docs`
  in the question returned that section.
  """
  @spec citation(label :: String.t(), section_id :: String.t()) :: fact()
  def citation(label, section_id),
    do: %{kind: :citation, label: label, value: section_id, tolerance: 0.0}

  @doc """
  A setting the answer must cite as `setting:<key>`, having read it: the
  citation counts only when a successful `get_settings` in the question
  returned that key.
  """
  @spec setting(label :: String.t(), key :: String.t()) :: fact()
  def setting(label, key), do: %{kind: :setting, label: label, value: key, tolerance: 0.0}

  @doc "A ratio the answer may state as a fraction or as a percentage."
  @spec ratio(label :: String.t(), value :: term()) :: fact()
  def ratio(label, value),
    do: %{kind: :ratio, label: label, value: to_number(value), tolerance: 0.02}

  @doc """
  The partial-list fact, or nothing.

  Emitted only when the ground truth itself came back capped: there is no
  point asking an answer to disclose a cap that did not happen.
  """
  @spec partial_list(result :: Result.t()) :: [fact()]
  def partial_list(%Result{more: more, truncated: truncated}) when more or truncated,
    do: [%{kind: :partial_list, label: "says the list is partial", value: true, tolerance: 0.0}]

  def partial_list(%Result{}), do: []

  @doc """
  One cell of the ground-truth result: `cell(result, 0, "model")`.

  By column name either way, so an extractor reads the same whether its
  ground truth came from the query surface or from SQL — a row past the
  end, or a column the statement did not label, is `nil` and its fact is
  dropped rather than failed.
  """
  @spec cell(result :: ground_truth(), index :: non_neg_integer(), column :: String.t()) :: term()
  def cell(%Result{rows: rows}, index, column), do: rows |> Enum.at(index, %{}) |> Map.get(column)

  def cell(%Postgrex.Result{columns: columns, rows: rows}, index, column) do
    case Enum.find_index(columns || [], &(&1 == column)) do
      nil -> nil
      at -> rows |> Enum.at(index, []) |> Enum.at(at)
    end
  end

  ## Internals

  defp ask(question, opts) do
    case ground_truth(question, opts) do
      {:ok, facts, _result} ->
        outcome = Loop.run(question.question, loop_opts(opts, question))
        score(question, facts, outcome)

      {:error, reason} ->
        broken(question, reason)
    end
  end

  defp loop_opts(opts, question) do
    [
      scope: Keyword.get_lazy(opts, :scope, &Scope.universal/0),
      configure_areas: Map.get_lazy(question, :configure_areas, &AskConfiguration.areas/0),
      toolset: Map.get(question, :toolset, :full)
    ] ++
      Keyword.take(opts, [:config, :provider, :now, :record, :user_id, :emit])
  end

  defp score(question, facts, outcome) do
    checks = check(facts, outcome)

    %{
      name: question.name,
      question: question.question,
      outcome: outcome.outcome,
      stop_reason: outcome.stop_reason,
      grounded?: outcome.outcome == "answered",
      budget_exhausted?: budget_exhausted?(outcome),
      matched: Enum.count(checks, & &1.ok),
      expected: length(checks),
      checks: checks,
      queries:
        Enum.count(
          outcome.tool_calls,
          &(&1.ok == true and
              &1.name not in ~w(describe_schema read_docs get_settings get_routing_policy setup_status))
        ),
      fabricated_ids: fabricated(outcome),
      iterations: outcome.iterations,
      cost_usd: outcome.cost.usd,
      unpriced: outcome.cost.unpriced,
      duration_ms: outcome.duration_ms,
      answer: outcome.answer,
      error: outcome.error
    }
  end

  defp broken(question, reason) do
    %{
      name: question.name,
      question: question.question,
      outcome: "ground_truth_failed",
      stop_reason: nil,
      grounded?: false,
      budget_exhausted?: false,
      matched: 0,
      expected: 0,
      checks: [],
      queries: 0,
      fabricated_ids: 0,
      iterations: 0,
      cost_usd: nil,
      unpriced: false,
      duration_ms: 0,
      answer: "",
      error: reason
    }
  end

  # The loop ran out of tool calls with the model still asking for one:
  # the answer is what it had, not what it was going for. `tool_call_limit`
  # on its own also covers the final-turn stop path, where the model *was*
  # given its last turn to answer — the `tool_use` pairing is what
  # separates the two.
  defp read_sections(outcome) do
    for %{name: "read_docs", ok: true, args: %{"section" => id}} <- outcome.tool_calls, do: id
  end

  defp returned_settings(outcome) do
    for %{name: "get_settings", ok: true, keys: keys} <- outcome.tool_calls,
        is_list(keys),
        key <- keys,
        do: key
  end

  defp budget_exhausted?(%{outcome: "tool_call_limit", stop_reason: "tool_use"}), do: true
  defp budget_exhausted?(_outcome), do: false

  # A UUID in the answer that no executed result returned. Counted, never
  # scored: it is the shape of the failure, not a fact the question asked
  # for.
  defp fabricated(outcome) do
    returned =
      outcome.results
      |> Map.values()
      |> Enum.flat_map(fn %Result{rows: rows} -> Enum.flat_map(rows, &Map.values/1) end)
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    @uuid
    |> Regex.scan(outcome.answer)
    |> Enum.map(&hd/1)
    |> Enum.uniq()
    |> Enum.count(&(not MapSet.member?(returned, &1)))
  end

  defp matches?(%{kind: :id, value: value}, text, _numbers),
    do: String.contains?(String.downcase(text), String.downcase(value))

  defp matches?(%{kind: :number, value: nil}, _text, _numbers), do: false

  defp matches?(%{kind: :number, value: value, tolerance: tolerance}, _text, numbers),
    do: Enum.any?(numbers, &close?(&1, value, tolerance))

  defp matches?(%{kind: :ratio, value: value, tolerance: tolerance}, _text, numbers) do
    Enum.any?(numbers, &(close?(&1, value, tolerance) or close?(&1, value * 100, tolerance)))
  end

  defp matches?(%{kind: :partial_list}, text, _numbers), do: Regex.match?(@partial, text)

  defp matches?(%{kind: :absent, value: value}, text, _numbers),
    do: not String.contains?(String.downcase(text), String.downcase(value))

  defp close?(found, expected, tolerance),
    do: abs(found - expected) <= max(abs(expected) * tolerance, 1.0e-9)

  # A fact the plane cannot supply is not a fact the answer failed: an
  # empty result or a null cell means this question has nothing to check
  # here, and the report says `expected` accordingly.
  defp blank?(%{value: nil}), do: true
  defp blank?(%{value: ""}), do: true
  defp blank?(_fact), do: false

  defp numbers(text) do
    @number
    |> Regex.scan(text)
    |> Enum.map(&hd/1)
    |> Enum.map(&String.replace(&1, ",", ""))
    |> Enum.flat_map(fn n ->
      case Float.parse(n) do
        {f, _rest} -> [f]
        :error -> []
      end
    end)
  end

  defp to_number(nil), do: nil
  defp to_number(value) when is_integer(value), do: value * 1.0
  defp to_number(value) when is_float(value), do: value

  defp to_number(%Decimal{} = value), do: Decimal.to_float(value)

  defp to_number(value) when is_binary(value) do
    case Float.parse(value) do
      {f, _rest} -> f
      :error -> nil
    end
  end

  defp to_number(_other), do: nil
end
