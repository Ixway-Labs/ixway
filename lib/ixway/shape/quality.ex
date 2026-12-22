defmodule Ixway.Shape.Quality do
  @moduledoc """
  The measured quality impact of each shaping family — the second of the
  two numbers beside every toggle — read from a committed benchmark harness manifest.

  ADR-0022: no number without its manifest. The benchmark harness is run through ixway
  under a configuration (a set of families), and the committed result
  states cost per solved task against the unshaped baseline with the
  manifest that produced it. This module only reads that file; it never
  computes a quality figure, and a family with no run is reported as
  **absent**, which the surface shows as such rather than as zero.

  The public source and release ship no benchmark harness evidence. Every family reads
  as unmeasured and lossy families stay store-locked unless a build supplies
  the file below, which the benchmark harness's `mix ixbench.shaping_quality`
  task emits. The
  environment layer remains the operator's explicit override.

  `priv/ixbench/shaping_quality.json`:

      {
        "runs": [
          {
            "families": ["json_array"],
            "cost_per_solved_task_delta_pct": -0.8,
            "solved_delta": 0,
            "tasks": 120,
            "manifest": "ixbench/manifests/2026-08-21-shaping-json_array.json",
            "ran_at": "2026-08-21T10:00:00Z"
          }
        ]
      }

  A family's figure is the most recent run whose configuration contains it.
  """

  @relative "ixbench/shaping_quality.json"

  @type run :: %{
          families: [String.t()],
          cost_per_solved_task_delta_pct: number() | nil,
          solved_delta: integer() | nil,
          tasks: non_neg_integer() | nil,
          manifest: String.t() | nil,
          ran_at: String.t() | nil,
          cost_per_solved_task_delta_ci_pct: [number()] | nil,
          eligible_blocks: non_neg_integer() | nil
        }

  @doc "Every committed run, newest first; `[]` when no manifest exists."
  @spec runs(Path.t()) :: [run()]
  # The default path is resolved at call time, not compiled in — see
  # `default_path/0`. Overridable only so the tests can point at a fixture;
  # nothing here is reachable from a request, and the settings page reads it
  # with no caller-supplied path.
  # sobelow_skip ["Traversal.FileModule"]
  def runs(path \\ default_path()) do
    with {:ok, json} <- File.read(path),
         {:ok, %{"runs" => runs}} when is_list(runs) <- Jason.decode(json) do
      runs
      |> Enum.map(&normalize/1)
      |> Enum.sort_by(& &1.ran_at, :desc)
    else
      _absent_or_malformed -> []
    end
  end

  @doc "The newest run that measured a configuration containing `family`, or `nil`."
  @spec for_family(family :: atom() | String.t(), Path.t()) :: run() | nil
  def for_family(family, path \\ default_path()) do
    name = to_string(family)
    Enum.find(runs(path), &(name in &1.families))
  end

  @doc """
  Whether the committed evidence clears `family` for the operator store:
  its newest run's cost per solved task **held or improved**: the 95%
  confidence interval of the delta does not exclude zero on the wrong side,
  i.e. its lower bound is at or below zero. An entry without an interval
  (older emitters) is judged on its point estimate. Quality (pass@1) is the report's own
  paired CI and is not re-judged here from the point counts: at k=2 a
  single exhausted run moves `solved_delta`, which is noise the report
  already accounts for. A family with no run, or a run with no delta, is
  not cleared — absent evidence is absent, never a pass (a lossy family
  stays unavailable until the benchmark harness says otherwise). The
  environment layer is not gated by this; it is how the evidence gets
  gathered.
  """
  @spec cleared?(family :: atom() | String.t(), Path.t()) :: boolean()
  def cleared?(family, path \\ default_path()) do
    case for_family(family, path) do
      %{cost_per_solved_task_delta_ci_pct: [low, _high]} when is_number(low) -> low <= 0
      %{cost_per_solved_task_delta_pct: delta} when is_number(delta) -> delta <= 0
      _absent_or_unmeasured -> false
    end
  end

  @doc """
  Where the committed manifest lives.

  Resolved on every call rather than compiled into a module attribute.
  `:code.priv_dir/1` at compile time bakes the *build* tree's path into the
  beam — `_build/prod/lib/ixway/priv/...` — and a release unpacks somewhere
  else entirely, so the file would never be found and every family would
  report "no benchmark harness run yet" forever, in production only. `File.read/1`
  fails soft, so nothing would have gone red.

  This is the repo's first runtime `priv_dir` use; `Ixway.Bench.Budget` is
  not the precedent it looks like, since its path is relative to the working
  directory of a bench run.

  A deployment that keeps its benchmark harness evidence outside the release sets
  `config :ixway, Ixway.Shape.Quality, path: "/path/to/shaping_quality.json"`.
  """
  @spec default_path() :: Path.t()
  def default_path do
    :ixway
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get_lazy(:path, fn -> Path.join(:code.priv_dir(:ixway), @relative) end)
  end

  defp normalize(run) do
    %{
      families: run |> Map.get("families", []) |> Enum.map(&to_string/1),
      cost_per_solved_task_delta_pct: Map.get(run, "cost_per_solved_task_delta_pct"),
      solved_delta: Map.get(run, "solved_delta"),
      tasks: Map.get(run, "tasks"),
      manifest: Map.get(run, "manifest"),
      ran_at: Map.get(run, "ran_at"),
      # The 95% CI of the cost delta, `[low, high]`, as the benchmark harness
      # emitter writes it; absent on older entries.
      cost_per_solved_task_delta_ci_pct: Map.get(run, "cost_per_solved_task_delta_ci_pct"),
      # How many tool-result blocks in the measured traffic this
      # family could actually fold. `0` is a *measured* result, not a missing
      # run — the lossless families found no eligible blocks in agent-coding
      # traffic — and the surface says so rather than reporting an absent
      # cost delta as "unmeasured".
      eligible_blocks: Map.get(run, "eligible_blocks")
    }
  end
end
