defmodule Mix.Tasks.Ixway.Ask.Eval do
  @shortdoc "Scores Ask's answers against ground-truth queries"

  @moduledoc """
  Runs the Ask evaluation set against the configured model and prints how
  much of each answer was actually true (ADR-0069's recommended-models
  evaluation; `Ixway.Ask.Eval`).

  Each question in `bench/ask_eval/questions.exs` carries ground truth
  this task derives itself — an ADR-0068 spec run through
  `Ixway.Query.run/3`, or SQL run read-only on `Ixway.QueryRepo`, which
  is the form that can catch an error the query surface makes. The model
  is then asked the question through the **real loop**, against the
  running gateway, and its answer is scored for the facts that ground
  truth produced: exact ids, numbers within a tolerance, strings the
  answer must *not* contain, and — when the ground truth came back
  capped — whether the answer disclosed that the list is partial.

      $ mix ixway.ask.eval
      $ mix ixway.ask.eval --mode single_query
      $ mix ixway.ask.eval --model qwen2.5-coder:32b --only top_models_by_spend
      $ mix ixway.ask.eval --markdown >> docs/ask.md

  ## Options

    * `--model` — ask a model other than `ask.model`; it must be one a
      configured backend already routes.
    * `--mode` — `auto` (default from `ask.mode`), `tools`, or
      `single_query`.
    * `--only` — run one question by name.
    * `--questions` — a question file other than the default set.
      `bench/ask_eval/configuration.exs` is the configuration set: questions
      answered from the configuration guide and scored on the `docs:`
      section each answer cites, having read it.
    * `--markdown` — print the per-question table as Markdown, for the
      evidence section of `docs/ask.md`.

  ## Reading the score

  `facts` is matched over expected for that question, and the overall
  score is the same ratio across the set. `grounded` is reported beside
  it and never folded in: an answer that ran no query and an answer that
  ran four and still got the number wrong are different failures, and
  the second is the one this task exists to find. `budget` is the other
  structural column, and needs no ground truth at all: `hit` means the
  loop stopped at `max_tool_calls` while the model was still calling
  tools, so the answer came out of an interrupted investigation. Both
  are summed in the summary line. `fabricated` counts UUIDs in the
  answer that no executed query returned.

  ## This spends real tokens

  Every question is a live `ixway_ask` request on the `ask` key, settled,
  priced and audited like any other — the set costs what a reader asking
  those questions would cost, and the run's total is printed.

  ## One Oban node, not two

  A Mix task that boots the application also boots Oban's queues — so an
  evaluation grabs derive and extract jobs it never meant to run and exits
  leaving them `executing` until `Lifeline` returns them. This task switches the queues off before
  starting the app: it asks and never derives.

  ## It still compiles, so it disturbs a server on the same build

  Switching the queues off fixes the second-node trap, not the build one.
  This is a compiling Mix task: run in the environment of a server started
  from the same checkout, it rewrites that build beneath the server, and
  Erlang purges the code those processes are executing. Against a live
  plane, drive the same evaluation **in-process on the running node**
  instead, from a remote console:

      {:ok, config} = Ixway.Ask.Config.resolve()
      questions = Ixway.Ask.Eval.load()
      report = Ixway.Ask.Eval.run(questions, config: config)

  `run/2` is synchronous and a question takes on the order of 30 seconds
  against a local model, so a set of nine is minutes rather than
  seconds — spawn an unlinked `Task` and write the report where you can
  poll it if the caller cannot wait that long.
  """

  use Mix.Task

  alias Ixway.Ask.{Config, Eval}

  @requirements ["app.config"]

  @switches [model: :string, mode: :string, only: :string, questions: :string, markdown: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    shell = Mix.shell()

    with {:ok, config} <- resolve(opts),
         {:ok, questions} <- questions(opts) do
      shell.info(
        "Asking #{length(questions)} question(s) as #{config.model} on #{config.backend_id} " <>
          "(mode #{config.mode}).\n"
      )

      report = Eval.run(questions, config: config)

      if opts[:markdown], do: markdown(shell, report), else: table(shell, report)
      summary(shell, report)
    else
      {:off, reason} ->
        shell.error(Config.reason_text(reason))
        exit({:shutdown, 1})

      {:error, message} ->
        shell.error(message)
        exit({:shutdown, 1})
    end
  end

  defp resolve(opts) do
    with {:ok, config} <- Config.resolve(),
         {:ok, config} <- put_model(config, opts[:model]) do
      put_mode(config, opts[:mode])
    end
  end

  defp put_model(config, nil), do: {:ok, config}
  defp put_model(config, model), do: Config.put_model(config, model)

  defp put_mode(config, nil), do: {:ok, config}

  defp put_mode(config, mode) when mode in ~w(auto tools single_query),
    do: {:ok, %{config | mode: String.to_existing_atom(mode)}}

  defp put_mode(_config, mode),
    do: {:error, "unknown --mode #{inspect(mode)}; one of auto, tools, single_query"}

  defp questions(opts) do
    questions =
      case opts[:questions] do
        nil -> Eval.load()
        path -> Eval.load(path)
      end

    case opts[:only] do
      nil ->
        {:ok, questions}

      name ->
        case Enum.filter(questions, &(&1.name == name)) do
          [] -> {:error, "no question named #{inspect(name)}; have: #{names(questions)}"}
          selected -> {:ok, selected}
        end
    end
  end

  defp names(questions), do: Enum.map_join(questions, ", ", & &1.name)

  defp table(shell, report) do
    shell.info(
      String.pad_trailing("question", 30) <>
        String.pad_trailing("grounded", 18) <>
        String.pad_trailing("budget", 8) <>
        String.pad_trailing("facts", 8) <>
        String.pad_trailing("queries", 9) <>
        String.pad_trailing("iters", 7) <>
        String.pad_trailing("cost", 11) <> "elapsed"
    )

    for row <- report.rows do
      shell.info(
        String.pad_trailing(row.name, 30) <>
          String.pad_trailing(if(row.grounded?, do: "yes", else: row.outcome), 18) <>
          String.pad_trailing(budget(row), 8) <>
          String.pad_trailing("#{row.matched}/#{row.expected}", 8) <>
          String.pad_trailing(to_string(row.queries), 9) <>
          String.pad_trailing(to_string(row.iterations), 7) <>
          String.pad_trailing(cost(row), 11) <> seconds(row.duration_ms)
      )

      for check <- row.checks, not check.ok do
        shell.info("    missed #{check.kind}: #{check.label} = #{inspect(check.expected)}")
      end

      if row.fabricated_ids > 0 do
        shell.info("    #{row.fabricated_ids} id(s) in the answer that no query returned")
      end

      if row.error, do: shell.info("    error: #{inspect(row.error)}")
    end

    shell.info("")
  end

  defp markdown(shell, report) do
    shell.info("| Question | Grounded | Budget | Facts | Queries | Iterations | Cost | Elapsed |")
    shell.info("|---|---|---|---|---|---|---|---|")

    for row <- report.rows do
      shell.info(
        "| `#{row.name}` | #{if row.grounded?, do: "yes", else: row.outcome} | " <>
          "#{budget(row)} | #{row.matched}/#{row.expected} | #{row.queries} | " <>
          "#{row.iterations} | #{cost(row)} | #{seconds(row.duration_ms)} |"
      )
    end

    shell.info("")
  end

  defp summary(shell, report) do
    shell.info(
      "Score: #{report.matched}/#{report.expected} facts (#{percent(report.score)}), " <>
        "#{report.grounded}/#{report.questions} grounded, " <>
        "#{report.budget_exhausted}/#{report.questions} out of tool budget, " <>
        "#{cost(report)}, #{seconds(report.duration_ms)}"
    )
  end

  defp budget(%{budget_exhausted?: true}), do: "hit"
  defp budget(_row), do: "ok"

  defp cost(%{unpriced: true}), do: "UNPRICED"
  defp cost(%{cost_usd: nil}), do: "—"
  defp cost(%{cost_usd: usd}), do: "$" <> Decimal.to_string(Decimal.round(usd, 4), :normal)

  defp seconds(ms), do: "#{Float.round(ms / 1000, 1)}s"

  defp percent(ratio), do: "#{Float.round(ratio * 100, 1)}%"
end
