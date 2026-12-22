defmodule Ixway.Pricing.Overrides do
  @moduledoc """
  Hand-entered rates in the price table: overrides and negotiated rates,
  through one checked write path.

  Settings › Model Pricing's review and a control-MCP `prices.override` plan both
  validate, describe and declare rates here (ADR-0281 decision 5), so they
  share one authority check (`configure_pricing`, with assurance), one
  refusal on a managed installation, one consequence text and one write,
  `Ixway.Pricing.Table.declare/2`, which closes the rate each new one
  replaces and records a `"price"` change-log row.

  A rate is a `row/1` map: `pattern` (an exact model ID, or a prefix ending
  in `*`), `usage_type` (a meter from `Ixway.Pricing.PriceRow.usage_types/0`),
  `usd_per_million` (a `Decimal`, zero or more), `provenance` (`"override"`
  or `"negotiated"`), `source_ref` (where the number came from, required)
  and `backend_id` (nil for any provider).

  ## Fence

  `fence/1` pins, for each rate's `{pattern, usage_type, backend_id}`, the
  rows in effect now with exactly that pattern, meter and scope (their ids,
  rates and provenance). `declare/4` with a fence refuses with
  `:stale_revision` when any of them changed, so a rate planned against one
  state of the table is not written over another.
  """

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Billing.Authority
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.Connections
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Repo

  import Ecto.Query

  @provenances ~w(override negotiated)

  @typedoc "One hand-entered rate, as `row/1` returns it."
  @type row :: %{
          pattern: String.t(),
          usage_type: String.t(),
          usd_per_million: Decimal.t(),
          provenance: String.t(),
          source_ref: String.t(),
          backend_id: String.t() | nil
        }

  @typedoc """
  What `replaces/1` reads: a rate's target and kind. The page's draft passes
  its rate still as typed text, so the rate itself is not required here.
  """
  @type target :: %{
          required(:pattern) => String.t(),
          required(:usage_type) => String.t(),
          required(:backend_id) => String.t() | nil,
          required(:provenance) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "JSON-safe pins on the rows in effect for each rate's pattern, meter and scope."
  @type fence :: %{optional(String.t()) => [map()]}

  @doc "The provenances a hand-entered rate may have."
  @spec provenances() :: [String.t()]
  def provenances, do: @provenances

  @doc """
  A rate from its fields, or a sentence saying why it is not one. Reads no
  state: whether `backend_id` names a provider is `known_backend/2`'s check.
  `usd_per_million` may be a `Decimal`, a number or a numeric string.
  """
  @spec row(attrs :: map()) :: {:ok, row()} | {:error, String.t()}
  def row(attrs) when is_map(attrs) do
    pattern = text(attrs[:pattern])
    meter = attrs[:usage_type]

    with :ok <- pattern(pattern),
         :ok <- meter(meter),
         {:ok, rate} <- rate(attrs[:usd_per_million]),
         :ok <- provenance(attrs[:provenance]),
         {:ok, source} <- source(attrs[:source_ref], pattern, meter) do
      {:ok,
       %{
         pattern: pattern,
         usage_type: meter,
         usd_per_million: rate,
         provenance: attrs[:provenance],
         source_ref: source,
         backend_id: blank(attrs[:backend_id])
       }}
    end
  end

  defp pattern(""), do: {:error, "Name the model, or a prefix ending in *."}

  defp pattern(pattern) do
    prefix = String.trim_trailing(pattern, "*")

    cond do
      String.match?(pattern, ~r/\s/) or String.contains?(prefix, "*") or
          String.length(pattern) - String.length(prefix) > 1 ->
        {:error, "#{pattern} is not a model ID or a prefix ending in *."}

      prefix == "" ->
        {:error, "Name at least the start of a model ID before the *."}

      true ->
        :ok
    end
  end

  defp meter(meter) do
    if meter in PriceRow.usage_types(),
      do: :ok,
      else:
        {:error,
         "#{inspect(meter)} is not a meter; use one of #{Enum.join(PriceRow.usage_types(), ", ")}."}
  end

  defp rate(%Decimal{} = rate), do: non_negative(rate)
  defp rate(rate) when is_integer(rate), do: non_negative(Decimal.new(rate))
  defp rate(rate) when is_float(rate), do: non_negative(Decimal.from_float(rate))

  defp rate(rate) when is_binary(rate) do
    case Decimal.parse(String.trim(rate)) do
      {decimal, ""} -> non_negative(decimal)
      _invalid -> rate_error()
    end
  end

  defp rate(_rate), do: rate_error()

  defp non_negative(decimal) do
    if Decimal.inf?(decimal) or Decimal.nan?(decimal) or Decimal.negative?(decimal),
      do: rate_error(),
      else: {:ok, decimal}
  end

  defp rate_error, do: {:error, "Give the rate in US dollars per 1M as a number, zero or more."}

  defp provenance(provenance) when provenance in @provenances, do: :ok
  defp provenance(_provenance), do: {:error, "Choose override or negotiated."}

  defp source(source, pattern, meter) do
    case text(source) do
      "" ->
        {:error,
         "Name where the #{meter} rate for #{pattern} came from: a contract, invoice or ticket."}

      source ->
        {:ok, source}
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp blank(value) do
    case text(value) do
      "" -> nil
      value -> value
    end
  end

  @doc """
  The backend IDs a rate may be scoped to now: the served registry's, and
  those of `document` (the stored topology by default), which within a
  plan's transaction includes the providers its earlier operations added.
  """
  @spec backend_ids(document :: map() | nil) :: MapSet.t(String.t())
  def backend_ids(document \\ nil) do
    document = document || Connections.stored_document()

    stored =
      for %{"id" => id} when is_binary(id) <- Map.get(document, "backends", []), do: id

    MapSet.new(Enum.map(Registry.backends(), & &1.id) ++ stored)
  end

  @doc "`:ok` when a rate's backend is any provider or one of `backends`, else a sentence."
  @spec known_backend(row :: row(), backends :: MapSet.t(String.t())) ::
          :ok | {:error, String.t()}
  def known_backend(%{backend_id: nil}, _backends), do: :ok

  def known_backend(%{backend_id: id}, backends) do
    if MapSet.member?(backends, id),
      do: :ok,
      else:
        {:error,
         "#{id} is not a configured provider. Name an existing backend ID, or one a " <>
           "provider.add earlier in the same plan adds."}
  end

  @doc "The fence key of a rate: its pattern, meter and scope."
  @spec key(row :: row()) :: String.t()
  def key(row), do: Enum.join([row.pattern, row.usage_type, row.backend_id || ""], "|")

  @doc "Pins the rows in effect now for each rate's pattern, meter and scope (see the moduledoc)."
  @spec fence(rows :: [row()]) :: fence()
  def fence(rows) when is_list(rows) do
    now = DateTime.utc_now(:second)
    Map.new(rows, &{key(&1), in_effect(&1, now)})
  end

  defp in_effect(row, now) do
    Repo.all(
      from p in PriceRow,
        where: p.pattern == ^row.pattern and p.usage_type == ^row.usage_type,
        where: ^scope_match(row.backend_id),
        where: p.effective_from <= ^now,
        where: is_nil(p.effective_to) or p.effective_to > ^now,
        order_by: p.id,
        select: %{id: p.id, rate: p.usd_per_million, provenance: p.provenance}
    )
    |> Enum.map(fn pin ->
      %{
        "id" => pin.id,
        "usd_per_million" => Decimal.to_string(pin.rate, :normal),
        "provenance" => pin.provenance
      }
    end)
  end

  defp scope_match(nil), do: dynamic([p], is_nil(p.backend_id))
  defp scope_match(backend_id), do: dynamic([p], p.backend_id == ^backend_id)

  # ── What a rate does ────────────────────────────────────────────────────

  @doc "A rate as display text: \"$0.30 per 1M · override · ollama-cloud\"."
  @spec rate_text(row :: row()) :: String.t()
  def rate_text(row),
    do:
      "$#{Decimal.to_string(Decimal.new(row.usd_per_million), :normal)} per 1M · " <>
        "#{row.provenance} · #{row.backend_id || "any provider"}"

  @doc """
  The rate `Table.resolve/4` gives a rate's model and meter now, as text, or
  `"unpriced"` when there is none. For a prefix, the rows in effect for that
  exact pattern instead, or `"no rate for this prefix"`.
  """
  @spec before_text(row :: row()) :: String.t()
  def before_text(row) do
    if wildcard?(row.pattern) do
      case open_row(row, DateTime.utc_now(:second)) do
        nil ->
          "no rate for this prefix"

        current ->
          "$#{Decimal.to_string(current.usd_per_million, :normal)} per 1M · #{current.provenance}"
      end
    else
      case Table.provider_rate(row.pattern, row.usage_type, DateTime.utc_now(), row.backend_id) do
        {:ok, %{usd_per_million: rate, provenance: provenance}} ->
          "$#{Decimal.to_string(rate, :normal)} per 1M · #{provenance}"

        :unpriced ->
          "unpriced"
      end
    end
  end

  @doc """
  The rate a new one closes: the open row of the same pattern, meter, scope
  and provenance, as text, or nil when there is none.
  """
  @spec replaces(row :: target()) :: String.t() | nil
  def replaces(row) do
    case open_row(row, DateTime.utc_now(:second), row.provenance) do
      nil ->
        nil

      current ->
        "$#{Decimal.to_string(current.usd_per_million, :normal)} per 1M · #{current.source_ref}"
    end
  end

  defp open_row(row, now, provenance \\ nil) do
    Repo.one(
      from p in PriceRow,
        where: p.pattern == ^row.pattern and p.usage_type == ^row.usage_type,
        where: ^scope_match(row.backend_id),
        where: ^provenance_match(provenance),
        where: p.effective_from <= ^now,
        where: is_nil(p.effective_to) or p.effective_to > ^now,
        order_by: [desc: p.effective_from],
        limit: 1
    )
  end

  defp provenance_match(nil), do: dynamic(true)
  defp provenance_match(provenance), do: dynamic([p], p.provenance == ^provenance)

  @doc """
  The sentences that say what one rate does: `effect/1`, `precedence/0`,
  then `facts/2`. `facts` is as `facts/2` takes it, plus `:when`.
  """
  @spec consequences(row :: row(), facts :: map()) :: [String.t()]
  def consequences(row, facts \\ %{}),
    do: [effect(facts[:when] || "saved"), precedence()] ++ facts(row, facts)

  @doc """
  When a rate applies, after the moment it is written ("saved", or "the
  plan is approved").
  """
  @spec effect(moment :: String.t()) :: String.t()
  def effect(moment),
    do:
      "Takes effect when #{moment}, for requests settled from then on, and closes the rate it " <>
        "replaces at that moment. Requests already settled keep the price they settled at; " <>
        "history is never rewritten."

  @doc "How the table chooses between rates, in `Table.resolve/4`'s order."
  @spec precedence() :: String.t()
  def precedence,
    do:
      "A rate for one provider beats one for any provider, and an exact model beats a prefix; " <>
        "at the same scope, negotiated beats override beats catalogue."

  @doc """
  What is particular to one rate, each sentence led by `facts[:label]` when
  given. `facts` may carry:

  - `:replaces`: `replaces/1`'s text;
  - `:outranked_by`: `outranked_by/1`'s text;
  - `:missing`: a meter that has no rate where this one applies, so requests
    using it still settle unpriced.

  A $0 rate is said to be free, never unpriced.
  """
  @spec facts(row :: row(), facts :: map()) :: [String.t()]
  def facts(row, facts) do
    lead = if facts[:label], do: facts[:label] <> ": ", else: ""

    [
      facts[:replaces] && "replaces #{facts[:replaces]}.",
      facts[:outranked_by] &&
        "#{facts[:outranked_by]} still outranks it, so requests keep that rate.",
      zero?(row) &&
        "a rate of $0 prices these requests as free, which is not the same as unpriced.",
      facts[:missing] &&
        "no #{facts[:missing]} rate applies there, so a request that uses #{facts[:missing]} " <>
          "still settles UNPRICED until one is added."
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.map(&(lead <> capitalize(&1, lead)))
  end

  defp capitalize(sentence, ""),
    do: String.capitalize(String.first(sentence)) <> String.slice(sentence, 1..-1//1)

  defp capitalize(sentence, _lead), do: sentence

  defp zero?(row), do: Decimal.eq?(Decimal.new(row.usd_per_million), 0)

  @doc """
  The rate that would still win over `row` for its exact model once it is
  declared, as text, or nil when `row` would win or names a prefix. The row
  `row` closes is left out.
  """
  @spec outranked_by(row :: row()) :: String.t() | nil
  def outranked_by(row) do
    if wildcard?(row.pattern) do
      nil
    else
      now = DateTime.utc_now(:second)
      candidate = Map.put(row, :effective_from, now)

      row.pattern
      |> Table.provider_candidates(row.usage_type, now, row.backend_id)
      |> Enum.reject(&closes?(row, &1))
      |> Enum.find(
        &(Table.precedence(&1, row.backend_id) < Table.precedence(candidate, row.backend_id))
      )
      |> case do
        nil ->
          nil

        winner ->
          "A #{winner.provenance} rate of $#{Decimal.to_string(winner.usd_per_million, :normal)} " <>
            "per 1M for #{winner.pattern} (#{winner.backend_id || "any provider"})"
      end
    end
  end

  defp closes?(row, other),
    do:
      other.pattern == row.pattern and other.provenance == row.provenance and
        other.backend_id == row.backend_id

  @doc "Whether a pattern is a prefix wildcard."
  @spec wildcard?(pattern :: String.t()) :: boolean()
  def wildcard?(pattern), do: String.ends_with?(pattern, "*")

  # ── Writing ─────────────────────────────────────────────────────────────

  @doc """
  Declares `rows` for a person who may change pricing now, with assurance,
  in one transaction: each closes the rate it replaces (`Table.declare/2`)
  and records a `"price"` change-log row with `opts[:source]` (default
  `"browser"`; `"mcp"` inside an applied plan, `Ixway.Changes.source/1`).

  Refused with `:forbidden` without that authority, `:managed_pricing` on
  an installation whose prices change only through approved proposals,
  `:stale_revision` when `fence` (from `fence/1`) no longer matches, and a
  sentence for an invalid rate or an unknown backend (`opts[:backends]`,
  default `backend_ids/1`). A nil `fence` checks no pins.
  """
  @spec declare(
          scope :: Scope.t(),
          rows :: [map()],
          fence :: fence() | nil,
          opts :: keyword()
        ) ::
          {:ok, [struct()]}
          | {:error, :forbidden | :managed_pricing | :stale_revision | String.t() | term()}
  def declare(%Scope{} = scope, rows, fence \\ nil, opts \\ []) when is_list(rows) do
    Access.with_authority(scope, :configure_pricing, nil, fn ->
      with :ok <- Authority.legacy_write(),
           {:ok, rows} <- valid(rows, Keyword.get_lazy(opts, :backends, &backend_ids/0)),
           :ok <- fenced(rows, fence) do
        write(rows, Ixway.Changes.actor_id(scope), Keyword.get(opts, :source, "browser"))
      end
    end)
  end

  defp valid([], _backends), do: {:error, "Name at least one rate."}

  defp valid(rows, backends) do
    Enum.reduce_while(rows, {:ok, []}, fn attrs, {:ok, acc} ->
      with {:ok, row} <- row(attrs),
           :ok <- known_backend(row, backends),
           :ok <- once(row, acc) do
        {:cont, {:ok, [row | acc]}}
      else
        {:error, sentence} -> {:halt, {:error, sentence}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  @doc """
  `:ok` unless `earlier` already holds a rate with `row`'s pattern, meter,
  scope and provenance. An override and a negotiated rate for the same
  model are different claims and may be declared together.
  """
  @spec once(row :: row(), earlier :: [row()]) :: :ok | {:error, String.t()}
  def once(row, earlier) do
    if Enum.any?(earlier, &(key(&1) == key(row) and &1.provenance == row.provenance)),
      do:
        {:error,
         "The #{row.provenance} #{row.usage_type} rate for #{row.pattern} " <>
           "(#{row.backend_id || "any provider"}) is named twice; name each rate once."},
      else: :ok
  end

  defp fenced(_rows, nil), do: :ok

  defp fenced(rows, fence) when is_map(fence) do
    if fence(rows) == Map.take(fence, Enum.map(rows, &key/1)) and
         Enum.all?(rows, &Map.has_key?(fence, key(&1))),
       do: :ok,
       else: {:error, :stale_revision}
  end

  defp fenced(_rows, _fence), do: {:error, :stale_revision}

  defp write(rows, actor_id, source) do
    effective_from = DateTime.utc_now(:second)

    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
      case Table.declare(Map.put(row, :effective_from, effective_from),
             actor_id: actor_id,
             source: source
           ) do
        {:ok, declared} -> {:cont, {:ok, [declared | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, declared} -> {:ok, Enum.reverse(declared)}
      error -> error
    end
  end
end
