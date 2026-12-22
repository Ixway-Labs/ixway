defmodule Ixway.RoutingTestStrategy do
  @moduledoc """
  One configurable `Ixway.Gateway.Routing.Strategy` standing in for every
  shape the router's boundary has to survive.

  `:behaviour` selects the return: `:reverse` (the default) is a legitimate
  reordering, and the rest are the ways a strategy can fail to hold up its
  end — raising, exiting, throwing, returning a list that is not a
  permutation, returning something that is not the contract at all,
  declining outright, and ranking while declaring on its replay that it
  decided nothing (`:ranked_with_fallback`). The three non-local exits are
  separate cases because `rescue` catches only the first of them.

  `:reply_to` receives the context the router assembled, which is how a test
  asserts what a strategy is actually handed rather than what we hoped. A
  strategy under test never forces `context.prices`: whether the router
  resolved them eagerly is exactly what one of those tests is asserting.

  It exports `replay/4` too (ADR-0085 decision 1), reversing the same way
  `rank/3` does, so an offline evaluation over a decision this strategy
  ranked reproduces that ranking. `:replay_decline` is the seventh
  behaviour and the one only the evaluator sees: `rank/3` still ranks, so a
  decision gets recorded, and `replay/4` declines — which is `External`
  inline's shape, and what the report has to count rather than hide.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  @impl true
  def rank(context, candidates, opts) do
    report(Keyword.get(opts, :reply_to), context)
    behave(Keyword.get(opts, :behaviour, :reverse), candidates)
  end

  @impl true
  def replay(recorded, context, candidates, opts) do
    report(Keyword.get(opts, :reply_to), context)

    case Keyword.get(opts, :behaviour, :reverse) do
      :replay_decline ->
        :fallback

      # Every other behaviour is the same failure it is on the request path.
      # The offline boundary has to survive each of them exactly as the
      # router's does, so they are not re-enumerated here.
      behaviour ->
        case behave(behaviour, candidates) do
          {:ranked, ranked, replay} ->
            {:ranked, ranked, Map.put(replay, :replayed_from, map_size(recorded))}

          other ->
            other
        end
    end
  end

  # `:replay_decline` ranks normally: the point of it is a decision that got
  # recorded and then could not be re-derived from the record, which is
  # `External` inline's shape.
  defp behave(:reverse, candidates),
    do: {:ranked, Enum.reverse(candidates), replay_map(candidates)}

  defp behave(:replay_decline, candidates), do: behave(:reverse, candidates)

  # The eighth behaviour, and the one `:decline` cannot stand in for: a
  # strategy that *ranks* — onto the declared order, as
  # `Ixway.Gateway.Routing.Classifier` in `:deferred` does on a cold session
  # cache — while saying on its own replay that it decided nothing. The
  # router sees a `{:ranked, _, _}` either way; only `fallback` tells the two
  # apart, which is what ADR-0088's correction turns on.
  defp behave(:ranked_with_fallback, candidates) do
    replay = %{
      replay_map(candidates)
      | scores: [],
        verdict: nil,
        fallback: :no_cached_verdict
    }

    {:ranked, candidates, replay}
  end

  defp behave(:raise, _candidates), do: raise(ArgumentError, "strategy under test")
  defp behave(:exit, _candidates), do: exit(:boom)
  defp behave(:throw, _candidates), do: throw(:boom)
  defp behave(:garbage, _candidates), do: :not_the_contract
  defp behave(:decline, _candidates), do: :fallback

  defp behave(:drop_one, candidates),
    do: {:ranked, Enum.drop(candidates, 1), replay_map(candidates)}

  defp report(nil, _context), do: :ok
  defp report(pid, context) when is_pid(pid), do: send(pid, {:strategy_context, context})

  defp replay_map(candidates) do
    scores =
      candidates
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.map(fn {target, index} -> %{target: target, score: index * 1.0} end)

    %{
      strategy: "test-reverse",
      version: 1,
      feature_values: %{candidate_count: length(candidates)},
      scores: scores,
      verdict: :reversed,
      fallback: nil
    }
  end
end
