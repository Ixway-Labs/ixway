defmodule Ixway.Observe.Billed do
  @moduledoc """
  Why the session cost what it did, straight from provider usage.

  The accretion tree deliberately shows each unique block once — that is what
  makes attribution O(n) — but a bill is per *request*, replay included, and
  no re-weighting of the accretion tree can show it. This is a second
  per-session tree (the "billed view"): one node per request in dispatch
  order, whose leaves are the billing tiers the provider actually reported —
  cache read, cache writes by TTL, uncached input,
  thinking, visible output. Session-shaped replay is *visible* here as the
  same content billed under every later request, which is exactly the number
  the flame graph's accretion view exists to not double-count. The two views
  answer different questions on purpose.

  ## Read-time, synthetic, provider-authoritative

  Nothing here is derived or stored: nodes are computed from `usage` rows on
  read (`ADR-0006` — provider usage is authoritative), so this view exists
  even for a session that never derived. Leaves are created only for
  components the provider reported; a request whose components do not sum to
  its billed total keeps the difference as its own width, labelled
  `residual`, because a bill that quietly re-balances is worse than one that
  shows the gap. NULL usage stays NULL — a request with no counts is a
  sliver, not a zero.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [to_integer: 1]

  alias Ixway.Observe.FlameNode
  alias Ixway.{Pricing, Repo}

  @doc """
  Provider usage and priced spend for a session or its matching requests.

  Each meter retains reporting coverage. A partial sum is a known subtotal,
  not a complete count; no reported values yields nil, never a measured zero.
  Cache reads are a subset of total input. Cache writes remain a separate
  input tier, including the provider's reported TTL-specific writes.
  The cache-read share uses only requests with both input and cache reads
  reported.
  """
  @spec summary(session_id :: Ecto.UUID.t(), opts :: keyword()) :: map()
  def summary(session_id, opts \\ []) do
    requests = load(session_id, Keyword.get(opts, :request_ids))
    usage = Enum.map(requests, & &1.usage)
    priced = Enum.filter(requests, &(not &1.unpriced and not is_nil(&1.cost_usd)))

    %{
      requests: length(requests),
      input: meter(usage, &Pricing.total_input/1),
      output: meter(usage, & &1["output_tokens"]),
      cache_read: meter(usage, & &1["cache_read_tokens"]),
      cache_write: meter(usage, &cache_writes/1),
      cache_read_share: cache_read_share(usage),
      fresh_input: meter(usage, &Pricing.uncached_input/1),
      cost_usd: sum_known(Enum.map(priced, & &1.cost_usd), &Decimal.add/2),
      priced: length(priced)
    }
  end

  defp meter(usage, reader) do
    values = usage |> Enum.map(reader) |> Enum.reject(&is_nil/1)
    %{tokens: sum_known(values, &Kernel.+/2), reported: length(values)}
  end

  defp cache_writes(usage) do
    usage
    |> Map.take(~w(cache_write_tokens cache_write_5m_tokens cache_write_1h_tokens))
    |> Map.values()
    |> Enum.reject(&is_nil/1)
    |> sum_known(&Kernel.+/2)
  end

  defp cache_read_share(usage) do
    for %{"cache_read_tokens" => read} = row <- usage,
        is_integer(read) and read >= 0,
        input = Pricing.total_input(row),
        is_integer(input) and input >= read,
        reduce: %{read: 0, input: 0, reported: 0} do
      share ->
        %{read: share.read + read, input: share.input + input, reported: share.reported + 1}
    end
  end

  defp sum_known([], _add), do: nil
  defp sum_known([first | rest], add), do: Enum.reduce(rest, first, add)

  @typedoc "The billed tree plus the money strip beside it."
  @type t :: %{
          nodes: [FlameNode.t()],
          total_tokens: non_neg_integer(),
          # nil, never zero, when nothing in scope was priceable.
          cost_usd: Decimal.t() | nil,
          priced: non_neg_integer(),
          unpriced: non_neg_integer(),
          requests: non_neg_integer()
        }

  @doc """
  The billed tree for one session, optionally narrowed to `:request_ids`.

  Width is billed tokens — input side *and* output side, since both are paid
  for. Money rides beside the tree rather than as the width: tiers price
  differently, so token width and dollar width are different shapes, and
  mixing them draws neither.
  """
  @spec tree(session_id :: Ecto.UUID.t(), opts :: keyword()) :: t()
  def tree(session_id, opts \\ []) do
    requests = load(session_id, Keyword.get(opts, :request_ids))

    # The same width the request nodes take, so the root is the sum of its
    # children even when a provider reports components that exceed the total
    # it billed — a root that visibly fails to sum to its own children has
    # disproved the view in front of the reader.
    root_total = requests |> Enum.map(&request_width/1) |> Enum.sum()

    now = DateTime.utc_now()

    root = %FlameNode{
      id: "0000",
      parent_id: nil,
      sort_key: "0000",
      depth: 0,
      kind: "session",
      name: "billed, request by request",
      self_tokens: 0,
      total_tokens: root_total,
      method: nil,
      inserted_at: now
    }

    nodes =
      requests
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {request, index} -> request_nodes(request, index) end)

    request_count = length(requests)
    unpriced = Enum.count(requests, & &1.unpriced)
    priced = request_count - unpriced

    # A session whose every request is unpriced has an *unknown* cost, not a
    # free one — $0.00 would be the unpriced-is-not-zero failure with a straight face.
    cost =
      if priced > 0 do
        requests
        |> Enum.map(& &1.cost_usd)
        |> Enum.reject(&is_nil/1)
        |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
      end

    %{
      nodes: [root | nodes],
      total_tokens: root_total,
      cost_usd: cost,
      priced: priced,
      unpriced: unpriced,
      requests: request_count
    }
  end

  # The leaves, in billing-tier order. Each is `{label, tokens | nil}`;
  # a nil component was not reported and gets no leaf.
  defp components(usage) do
    output = usage["output_tokens"]
    thinking = usage["reasoning_tokens"]

    [
      {"Cache read", usage["cache_read_tokens"]},
      {"Cache write", usage["cache_write_tokens"]},
      {"Cache write, 5 minute", usage["cache_write_5m_tokens"]},
      {"Cache write, 1 hour", usage["cache_write_1h_tokens"]},
      {"Uncached input", Pricing.uncached_input(usage)},
      {"Output, reasoning", thinking},
      {"Output, text", visible_output(output, thinking)}
    ]
  end

  defp visible_output(nil, _thinking), do: nil
  defp visible_output(output, nil), do: output
  defp visible_output(output, thinking), do: max(output - thinking, 0)

  defp request_total(%{usage: usage}) do
    to_integer(Pricing.total_input(usage)) + to_integer(usage["output_tokens"])
  end

  # A request's drawn width. Normally its billed total; where the reported
  # components exceed it — `reasoning_tokens` above `output_tokens` is the
  # reachable case — the components win, because they are what the leaves
  # draw and a parent narrower than its children is not a tree.
  defp request_width(request) do
    max(request_total(request), explained(request))
  end

  defp explained(request) do
    request.usage
    |> components()
    |> Enum.reject(fn {_label, tokens} -> is_nil(tokens) end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.sum()
  end

  defp request_nodes(request, index) do
    key = "0000." <> pad(index)
    total = request_total(request)
    now = DateTime.utc_now()

    leaves =
      request.usage
      |> components()
      |> Enum.reject(fn {_label, tokens} -> is_nil(tokens) or tokens == 0 end)
      |> Enum.with_index(1)
      |> Enum.map(fn {{label, tokens}, leaf_index} ->
        %FlameNode{
          id: key <> "." <> pad(leaf_index),
          parent_id: key,
          sort_key: key <> "." <> pad(leaf_index),
          depth: 2,
          kind: "block",
          name: label,
          self_tokens: tokens,
          total_tokens: tokens,
          # Provider-reported numbers, verbatim (ADR-0006).
          method: "usage_exact",
          inserted_at: now
        }
      end)

    explained = leaves |> Enum.map(& &1.self_tokens) |> Enum.sum()

    request_node = %FlameNode{
      id: key,
      parent_id: "0000",
      sort_key: key,
      depth: 1,
      kind: "agent",
      name: request_name(request, index),
      # Any gap between the billed total and its reported components stays
      # visible as the request's own width rather than being re-balanced
      # away.
      self_tokens: max(total - explained, 0),
      total_tokens: max(total, explained),
      method: if(total > explained, do: "residual"),
      # The request the frame restates, so the graph can offer its page:
      # the id was selected by `load/2` and dropped here, which left the
      # billed view the one place a request was drawn but could not be
      # opened.
      ref_kind: "request",
      ref_id: request.id,
      inserted_at: now
    }

    [request_node | leaves]
  end

  defp request_name(request, index) do
    class = if request.request_class not in [nil, "main"], do: " · #{request.request_class}"
    "##{index} #{request.resolved_model}#{class}"
  end

  defp load(session_id, request_ids) do
    Repo.all(
      from r in "gateway_requests",
        where: r.derived_session_id == ^Ecto.UUID.dump!(session_id),
        where: ^request_filter(request_ids),
        order_by: [asc: r.requested_at],
        select: %{
          id: type(r.id, Ecto.UUID),
          resolved_model: r.resolved_model,
          request_class: r.request_class,
          usage: r.usage,
          cost_usd: r.cost_usd,
          unpriced: r.unpriced
        }
    )
    |> Enum.map(fn request -> %{request | usage: request.usage || %{}} end)
  end

  defp request_filter(nil), do: true
  defp request_filter(ids), do: dynamic([r], type(r.id, Ecto.UUID) in ^ids)

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(4, "0")
end
