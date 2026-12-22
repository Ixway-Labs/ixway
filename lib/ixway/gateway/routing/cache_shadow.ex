defmodule Ixway.Gateway.Routing.CacheShadow do
  @moduledoc """
  Shadow-only ranking from recent, tenant-scoped provider cache activity.

  A previous cache read is a weak continuity signal, not a guaranteed hit or
  a saving. The replay records the observed counts, never prompt bytes. This
  strategy is deliberately refused in enforce mode by `Ixway.Gateway.Intent`.
  """

  @behaviour Ixway.Gateway.Routing.Strategy

  alias Ixway.Gateway.Routing.CacheEvidence

  @impl true
  def validate_opts([]), do: :ok
  def validate_opts(_), do: {:error, "cache shadow takes no options"}

  @impl true
  def rank(context, candidates, []) do
    rows =
      Enum.map(candidates, fn target ->
        evidence = CacheEvidence.lookup(context.virtual_key_id, context.session_id, target)
        read = if match?({:ok, _}, evidence), do: elem(evidence, 1).read_tokens, else: 0
        write = if match?({:ok, _}, evidence), do: elem(evidence, 1).write_tokens, else: 0
        %{target: target, score: read + write, read_tokens: read, write_tokens: write}
      end)

    ordered = rows |> Enum.sort_by(&(-&1.score)) |> Enum.map(& &1.target)

    {:ranked, ordered,
     %{
       strategy: "cache_shadow",
       version: 1,
       feature_values: %{basis: "recent_provider_usage_same_key_session_target"},
       scores: rows,
       verdict:
         if(Enum.any?(rows, &(&1.score > 0)), do: "observed_activity", else: "no_activity"),
       fallback: if(Enum.all?(rows, &(&1.score == 0)), do: "no_recent_activity", else: nil)
     }}
  end

  @impl true
  def replay(
        %{"strategy" => "cache_shadow", "version" => 1, "scores" => scores},
        _context,
        candidates,
        []
      )
      when is_list(scores) do
    with true <- length(scores) == length(candidates),
         true <- Enum.all?(scores, &valid_score?(&1, candidates)),
         true <- Enum.sort(Enum.map(scores, &normalize_score(&1).target)) == Enum.sort(candidates) do
      rows = Enum.map(scores, &normalize_score/1)
      ordered = rows |> Enum.sort_by(&(-&1.score)) |> Enum.map(& &1.target)

      {:ranked, ordered,
       %{
         strategy: "cache_shadow",
         version: 1,
         feature_values: %{basis: "recent_provider_usage_same_key_session_target"},
         scores: rows,
         verdict:
           if(Enum.any?(rows, &(&1.score > 0)), do: "observed_activity", else: "no_activity"),
         fallback: if(Enum.all?(rows, &(&1.score == 0)), do: "no_recent_activity", else: nil)
       }}
    else
      _ -> :fallback
    end
  end

  def replay(_recorded, _context, _candidates, _opts), do: :fallback

  defp valid_score?(row, candidates) when is_map(row) do
    target = row["target"] || row[:target]

    target =
      if is_map(target),
        do: %{
          backend: target["backend"] || target[:backend],
          model: target["model"] || target[:model]
        }

    score = row["score"] || row[:score]
    target in candidates and is_integer(score) and score >= 0
  end

  defp valid_score?(_row, _candidates), do: false

  defp normalize_score(row) do
    target = row["target"] || row[:target]

    target = %{
      backend: target["backend"] || target[:backend],
      model: target["model"] || target[:model]
    }

    %{
      target: target,
      score: row["score"] || row[:score],
      read_tokens: row["read_tokens"] || row[:read_tokens] || 0,
      write_tokens: row["write_tokens"] || row[:write_tokens] || 0
    }
  end
end
