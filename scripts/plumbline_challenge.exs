defmodule Ixway.PlumblineChallenge do
  @moduledoc false
  alias Plumbline.Mutation
  alias Plumbline.Mutation.Mutator

  # Select by function and operator. Mutation numbers change when earlier code moves.
  @operators [:arithmetic_swap, :comparison_swap, :logical_swap, :condition_negate]

  def run(id, module, functions, minimum) do
    path = module.module_info(:compile)[:source] |> to_string() |> Path.relative_to_cwd()
    {:ok, ast} = Mutator.parse(File.read!(path), path)

    mutations =
      ast
      |> Mutator.sites(file: path, modules: [inspect(module)])
      |> Mutator.numbered()
      |> Enum.filter(&(&1.function in functions and &1.operator in @operators))

    if length(mutations) < minimum or functions -- Enum.map(mutations, & &1.function) != [] do
      Mix.raise(
        "Review the mutation targets for #{id}. Expected at least #{minimum} changes across #{inspect(functions)}."
      )
    end

    [report] = Mutation.run([id], only: Enum.map_join(mutations, ",", & &1.id))

    unless report["summary"]["killed"] == length(mutations) do
      Mix.raise(
        "Every selected #{id} mutation must be killed. Inspect cover/plumbline/challenges."
      )
    end
  end
end

if Mix.env() != :test, do: Mix.raise("Run the Plumbline challenges in MIX_ENV=test.")

alias Ixway.PlumblineChallenge, as: Challenge
Challenge.run("budget.admission", Ixway.Gateway.Budget, ~w(enforce/2), 5)
Challenge.run("billing.interval", Ixway.Gateway.BillingPolicy, ~w(active?/2), 5)

Challenge.run(
  "routing.fallback",
  Ixway.Gateway.Fallback,
  ~w(validate!/1 primary/2 inspect_refusal?/4 target/3),
  10
)

Challenge.run(
  "pricing.tiers",
  Ixway.Pricing.TierRates,
  ~w(build/2 message_cache_matches?/2 combine/2 unit/3),
  14
)

Challenge.run(
  "tenant.authority",
  Ixway.SharedRuntime.Context,
  ~w(valid_fence?/1 valid_actor?/1 current_expiry?/1),
  19
)

Challenge.run("quotes.limits", Ixway.Economics.Quotes, ~w(output_cap/1 cap/2 scope_headers/1), 17)

Challenge.run(
  "extraction.closed_turn",
  Ixway.Observe.Extract.Ephemeral,
  ~w(last_closed/1 digest_messages/1),
  2
)
