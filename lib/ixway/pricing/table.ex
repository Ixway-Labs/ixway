defmodule Ixway.Pricing.Table do
  @moduledoc """
  The `Ixway.Pricing` implementation over the `price_rows` table, snapshotted
  into ETS (exact patterns) and `:persistent_term` (wildcard candidates).

  Row selection order, most-specific wins:

  1. backend-scoped exact pattern
  2. backend-scoped wildcard
  3. unscoped exact pattern
  4. unscoped wildcard

  Within a tier: rows in effect at `at` (`effective_from <= at <
  effective_to`), provenance rank first (`negotiated > override > amortized >
  catalog` — a negotiated rate is what the customer actually pays, and a
  newer catalog row must not displace it), then newest `effective_from`.

  ## Snapshot coherence

  Same contract as `Ixway.Gateway.KeyCache`: a mutation writes
  Postgres, reloads the local snapshot, then broadcasts `:pricing_refresh` on
  `topic/0`; every node's Table subscribes and reloads on a remote-origin
  announcement. A jittered periodic sweep — re-armed from its own handler,
  never `:timer.send_interval` — bounds staleness when a broadcast is missed,
  or was never heard at all, as when `mix ixway.pricing.seed` seeds from its
  own unclustered BEAM.
  """

  @behaviour Ixway.Pricing

  use GenServer

  import Ecto.Query

  alias Ixway.Billing.Authority
  alias Ixway.Pricing.Basis
  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.TenantTable
  alias Ixway.Pricing.UndeclaredPrice
  alias Ixway.Repo
  alias Ixway.SharedRuntime.Context

  @exact :ixway_pricing_exact
  @wild_key {__MODULE__, :wildcards}
  @topic "ixway:pricing"
  @sweep_interval :timer.seconds(60)
  @provenance_rank %{"negotiated" => 0, "override" => 1, "amortized" => 2, "catalog" => 3}

  ## Client API

  @doc "Starts the process that owns the local price indexes."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the PubSub topic used to announce price changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Reloads the ETS snapshot from Postgres. Called after seeding/overrides."
  @spec refresh() :: :ok | {:error, :managed_pricing}
  def refresh do
    if Context.bound?(),
      do: {:error, :managed_pricing},
      else: GenServer.call(__MODULE__, :refresh)
  end

  @doc """
  Announces a pricing change so every subscribed node reloads its snapshot.

  Broadcast *after* Postgres and the local reload, mirroring
  `Ixway.Gateway.Keys` — in that order, before the mutation returns.
  """
  @spec broadcast_refresh() :: :ok | {:error, :managed_pricing}
  def broadcast_refresh do
    if Context.bound?() do
      {:error, :managed_pricing}
    else
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, node(), :pricing_refresh})
    end
  end

  @doc "Bulk-inserts price rows, refreshes the local snapshot, and broadcasts."
  @spec put_rows([map()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def put_rows(rows) when is_list(rows) do
    with :ok <- local_write(), do: put_local_rows(rows)
  end

  defp local_write do
    if Context.bound?(), do: {:error, :managed_pricing}, else: Authority.legacy_write()
  end

  defp put_local_rows(rows) do
    changesets = Enum.map(rows, &PriceRow.changeset(%PriceRow{}, &1))

    case Enum.find(changesets, &(not &1.valid?)) do
      nil ->
        now = DateTime.utc_now(:second)

        entries =
          Enum.map(changesets, fn changeset ->
            changeset
            |> Ecto.Changeset.apply_changes()
            |> Map.take([
              :pattern,
              :usage_type,
              :usd_per_million,
              :effective_from,
              :effective_to,
              :provenance,
              :source_ref,
              :backend_id
            ])
            |> Map.merge(%{
              id: Ecto.UUID.generate(),
              inserted_at: now,
              updated_at: now
            })
          end)

        {:ok, count} =
          Repo.transaction(fn ->
            {count, _} = Repo.insert_all(PriceRow, entries)
            Enum.each(entries, &log_price(&1, "declared", %{}, []))
            count
          end)

        Ixway.Commands.after_commit(fn ->
          refresh()
          broadcast_refresh()
        end)

        {:ok, count}

      invalid ->
        {:error, invalid}
    end
  end

  @doc """
  Declares a rate that **supersedes** the one it replaces, rather than sitting
  beside it.

  `put_rows/1` accumulates: declaring a new negotiated rate for a model left
  the previous one open-ended and in force, and the resolver then picked
  between two rows that were both true. That resolves *correctly* today (rank,
  then newest `effective_from`) and reads as an unanswerable question in an
  audit — "which of these two rates was the contract on 4 March?"

  So this closes the open row it replaces at exactly the new row's
  `effective_from`, in one transaction. History is preserved rather than
  rewritten, which is the whole point of the time dimension (ADR-0005):
  re-pricing a three-month-old request still finds the rate that was in force
  then, and finds exactly one.

  "The one it replaces" is the open row with the same
  `{pattern, usage_type, backend_id, provenance}`. A negotiated rate does not
  close a catalog row — they are different claims about the same model, and
  provenance rank already decides between them.
  """
  @spec declare(attrs :: map(), opts :: keyword()) ::
          {:ok, struct()} | {:error, Ecto.Changeset.t() | :managed_pricing}
  def declare(attrs, opts \\ []) do
    with :ok <- local_write(), do: declare_local(attrs, opts)
  end

  defp declare_local(attrs, opts) do
    changeset = PriceRow.changeset(%PriceRow{}, attrs)

    result =
      Repo.transaction(fn ->
        case Repo.insert(changeset) do
          {:ok, row} ->
            {closed, _} = supersede_prior(row)
            log_price(row, "declared", %{"superseded" => closed}, opts)
            row

          {:error, invalid} ->
            Repo.rollback(invalid)
        end
      end)

    case result do
      {:ok, row} ->
        Ixway.Commands.after_commit(fn ->
          refresh()
          broadcast_refresh()
        end)

        {:ok, row}

      {:error, invalid} ->
        {:error, invalid}
    end
  end

  defp supersede_prior(%PriceRow{} = row) do
    Repo.update_all(
      from(p in PriceRow,
        where: p.id != ^row.id,
        where: p.pattern == ^row.pattern and p.usage_type == ^row.usage_type,
        where: p.provenance == ^row.provenance,
        where: p.effective_from <= ^row.effective_from,
        where: is_nil(p.effective_to) or p.effective_to > ^row.effective_from,
        where: ^backend_match(row.backend_id)
      ),
      set: [effective_to: row.effective_from, updated_at: DateTime.utc_now(:second)]
    )
  end

  # The change log (ADR-0281 decision 5): one row per declared rate, its
  # subject the model pattern. `opts` may name the `:actor_id` and `:source`.
  @logged_fields [
    :pattern,
    :usage_type,
    :usd_per_million,
    :provenance,
    :backend_id,
    :source_ref,
    :effective_from,
    :effective_to
  ]

  defp log_price(row, action, extra, opts) do
    Ixway.Changes.record!(
      %{
        subject_type: "price",
        subject_id: row.pattern,
        action: action,
        after: row |> Ixway.Changes.summary(@logged_fields) |> Map.merge(extra),
        source: Keyword.get(opts, :source, "internal")
      },
      Keyword.get(opts, :actor_id)
    )
  end

  # NULL is a value here, not a wildcard: an unscoped row is superseded only by
  # another unscoped row, and a per-deployment rate only by one for the same
  # deployment.
  defp backend_match(nil), do: dynamic([p], is_nil(p.backend_id))
  defp backend_match(backend_id), do: dynamic([p], p.backend_id == ^backend_id)

  @doc """
  The rate in effect for one `model × usage_type` at an instant, from ETS.

  A backend-scoped row beats an unscoped one and an exact pattern beats a
  wildcard; `:unpriced` is a first-class answer and never a silent zero.
  Documented rather than left implicit because it is cited by name outside
  this module — ADR-0085 makes it the basis on which a replayed routing
  decision's cost is computed, at the request's own `requested_at` — and an
  `@impl` function with no `@doc` is hidden from the docs those references
  resolve against.
  """
  @impl Ixway.Pricing
  def resolve(model, usage_type, at, backend_id \\ nil) do
    match_price(matching_rows(model, usage_type), at, backend_id)
  end

  @doc """
  The token rate an operator sees for the current serving deployment. A
  local model with no declared rate shows what the local pricing policy
  fills in (`Ixway.Pricing.UndeclaredPrice`).
  """
  @spec provider_rate(
          model :: String.t() | nil,
          meter :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: {:ok, map()} | :unpriced
  def provider_rate(model, meter, at, backend_id) do
    if Basis.local_tokens?(backend_id),
      do: UndeclaredPrice.local_rate(model, meter, at, backend_id),
      else: resolve(model, meter, at, backend_id)
  end

  @doc "The stored rows that compete for a meter on the current serving deployment."
  @spec provider_candidates(
          model :: String.t() | nil,
          meter :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: [map()]
  def provider_candidates(model, meter, at, backend_id) do
    if Basis.local_tokens?(backend_id),
      do: local_candidates(model, meter, at, backend_id),
      else: candidates(model, meter, at, backend_id)
  end

  @doc """
  A self-hosted token rate the operator declared for the meter, or
  `:unpriced`. What an undeclared local meter costs is the local pricing
  policy's answer (`Ixway.Pricing.UndeclaredPrice.local_rate/5`), not this
  table's. Requests settled before that policy existed carry provenance
  `local_default` at $0 and are not rewritten.
  """
  @spec local_rate(
          model :: String.t() | nil,
          meter :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: {:ok, map()} | :unpriced
  def local_rate(model, meter, at, backend_id) do
    case local_candidates(model, meter, at, backend_id) do
      [] -> :unpriced
      [best | _] -> resolved_row(best)
    end
  end

  @doc """
  The API catalogue rate for a model's meter, whichever provider lists it:
  the `api_equivalent` local pricing policy's estimate (ADR-0300). A row
  scoped to no provider wins as `resolve/4` ranks it. Otherwise the
  provider-scoped listings must agree on the rate; listings that disagree
  are no single API price, and the answer is `:unpriced`.
  """
  @spec api_equivalent_rate(String.t(), String.t(), DateTime.t()) ::
          {:ok, map()} | :unpriced
  def api_equivalent_rate(model, meter, at) do
    listings =
      model
      |> matching_rows(meter)
      |> Enum.filter(&(&1.provenance == "catalog" and in_effect?(&1, at)))

    case Enum.split_with(listings, &is_nil(&1.backend_id)) do
      {[_ | _] = unscoped, _scoped} ->
        best_row(unscoped, nil)

      {[], scoped} ->
        if scoped |> Enum.map(&Decimal.normalize(&1.usd_per_million)) |> Enum.uniq() |> length() ==
             1,
           do: best_row(scoped, nil),
           else: :unpriced
    end
  end

  @doc "Effective custom rates applicable to a locally served model."
  @spec local_candidates(
          model :: String.t() | nil,
          meter :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: [map()]
  def local_candidates(model, meter, at, backend_id) do
    model
    |> candidates(meter, at, backend_id)
    |> Enum.reject(&(&1.provenance == "catalog"))
  end

  @doc "Resolve a price inside the current tenant and distinguish a missing snapshot from an unpriced model."
  @spec tenant_rate(
          model :: String.t() | nil,
          meter :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: {:ok, map()} | :unpriced | {:error, :pricing_unavailable}
  def tenant_rate(model, usage_type, at, backend_id) do
    with {:ok, rows} <- TenantTable.fetch_rows(model, usage_type),
         do: match_price(rows, at, backend_id)
  end

  defp match_price(rows, at, backend_id) do
    rows
    |> Enum.filter(&(in_effect?(&1, at) and backend_ok?(&1, backend_id)))
    |> best_row(backend_id)
  end

  @doc """
  Every row in effect for one `model × usage_type` at an instant, the one
  `resolve/4` chooses first and the rows it outranks after it. For the Route
  inspector; the hot path calls `resolve/4`, which picks the same head without
  sorting.
  """
  @spec candidates(
          model :: String.t() | nil,
          usage_type :: String.t(),
          at :: DateTime.t(),
          backend_id :: String.t() | nil
        ) :: [map()]
  def candidates(model, usage_type, at, backend_id \\ nil) do
    matching_rows(model, usage_type)
    |> Enum.filter(&(in_effect?(&1, at) and backend_ok?(&1, backend_id)))
    |> Enum.sort_by(&sort_key(&1, backend_id))
  end

  ## Server

  @impl GenServer
  def init(opts) do
    # `{pattern, usage_type} => [row]`: a set of lists rather than a bag, so a
    # reload replaces each key in one write (`reload/0`).
    :ets.new(@exact, [:named_table, :set, :public, read_concurrency: true])

    warm? = Application.get_env(:ixway, :warm_caches, true)

    if warm?, do: load_snapshot()

    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)

    state = %{sweep_ref: nil}
    state = if Keyword.get(opts, :sweep, warm?), do: schedule_sweep(state), else: state

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    reload()
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({__MODULE__, origin, :pricing_refresh}, state) do
    # The writing node reloaded inline before broadcasting; only remote
    # announcements need applying. Reload is idempotent, so the filter is an
    # economy, not a correctness requirement.
    if origin != node(), do: reload()
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    # Backstop for a missed broadcast or a seed run from an unclustered Mix
    # task BEAM: staleness is bounded by the sweep interval, not the next
    # deploy.
    reload()
    {:noreply, schedule_sweep(state)}
  end

  defp schedule_sweep(state) do
    # Process.send_after re-armed from the handler, not send_interval — a
    # slow reload must not queue sweeps behind itself (docs/architecture.md#request-plane).
    jitter = :rand.uniform(10_000)
    %{state | sweep_ref: Process.send_after(self(), :sweep, @sweep_interval + jitter)}
  end

  # Query first, then replace per key, then prune. Emptying the table before
  # the query left every exact price missing for the query's duration — every
  # ~60s on every node — so a settlement resolving then recorded UNPRICED or a
  # wildcard rate into the ledger, and a request-path budget estimate read
  # zero. A reader now sees the old snapshot or the new one per key.
  defp reload, do: load_snapshot()

  defp load_snapshot do
    rows = Repo.all(PriceRow.snapshot_query())

    {wild, exact} = Enum.split_with(rows, &String.ends_with?(&1.pattern, "*"))

    current = Enum.group_by(exact, &{&1.pattern, &1.usage_type})

    # One object per key, so an insert replaces a key's rows atomically.
    :ets.insert(@exact, Map.to_list(current))
    prune(current)

    put_wildcards(wild)
  end

  # Only this process writes the table, so nothing re-adds a key between the
  # fold and the delete.
  defp prune(current) do
    stale =
      :ets.foldl(
        fn {key, _rows}, acc -> if Map.has_key?(current, key), do: acc, else: [key | acc] end,
        [],
        @exact
      )

    Enum.each(stale, &:ets.delete(@exact, &1))
  end

  # One prepared candidate list per usage_type, held in a single
  # :persistent_term map: hot-path reads are zero-copy, unlike an ETS lookup
  # which copies every wildcard row of the usage_type out of the bag per
  # resolve. The put is skipped when nothing changed, so the periodic sweep
  # does not trigger persistent_term's global GC every pass — only actual
  # price changes (rare) pay that cost.
  defp put_wildcards(rows) do
    prepared =
      rows
      |> Enum.group_by(& &1.usage_type)
      |> Map.new(fn {usage_type, group} -> {usage_type, prepare_candidates(group)} end)

    if :persistent_term.get(@wild_key, :undefined) != prepared do
      :persistent_term.put(@wild_key, prepared)
    end

    :ok
  end

  # Prefix pre-trimmed and rows pre-sorted by the backend-independent tail of
  # sort_key/2 at refresh time; the backend-match head still varies per
  # resolve, so best_row/2 does the final selection.
  defp prepare_candidates(rows) do
    rows
    |> Enum.sort_by(fn row ->
      {source_rank(row), -DateTime.to_unix(row.effective_from, :microsecond)}
    end)
    |> Enum.map(&{String.trim_trailing(&1.pattern, "*"), &1})
  end

  defp matching_rows(model, usage_type) do
    if Context.bound?() do
      case TenantTable.fetch_rows(model, usage_type) do
        {:ok, rows} -> rows
        {:error, :pricing_unavailable} -> []
      end
    else
      exact_rows(model, usage_type) ++ wildcard_rows(model, usage_type)
    end
  end

  defp exact_rows(model, usage_type) do
    case :ets.lookup(@exact, {model, usage_type}) do
      [{_key, rows}] -> rows
      [] -> []
    end
  end

  defp wildcard_rows(model, usage_type) when is_binary(model) do
    for {prefix, row} <- Map.get(:persistent_term.get(@wild_key, %{}), usage_type, []),
        String.starts_with?(model, prefix) do
      row
    end
  end

  # A request whose model never resolved has no name for a prefix to match.
  defp wildcard_rows(_model, _usage_type), do: []

  defp in_effect?(row, at) do
    DateTime.compare(row.effective_from, at) != :gt and
      (is_nil(row.effective_to) or DateTime.compare(at, row.effective_to) == :lt)
  end

  defp backend_ok?(%{backend_id: nil}, _backend_id), do: true
  defp backend_ok?(%{backend_id: scoped}, backend_id), do: scoped == backend_id

  defp best_row([], _backend_id), do: :unpriced

  defp best_row(candidates, backend_id) do
    # min_by, not sort_by |> hd: same winner (the first minimal element)
    # without sorting the candidates per resolve.
    best = Enum.min_by(candidates, &sort_key(&1, backend_id))

    resolved_row(best)
  end

  defp resolved_row(best),
    do:
      {:ok,
       %{usd_per_million: best.usd_per_million, provenance: best.provenance, row_id: best.id}}

  @doc """
  The order `resolve/4` ranks a row in for a request to `backend_id`: lower
  wins. A row scoped to that backend first, then an exact pattern over a
  wildcard, then provenance (`negotiated > override > amortized > catalog`),
  then the newest `effective_from`. `Ixway.Pricing.Overrides` says with it
  whether a planned rate would win.
  """
  @spec precedence(row :: map(), backend_id :: String.t() | nil) :: tuple()
  def precedence(row, backend_id), do: sort_key(row, backend_id)

  defp source_rank(%{provenance: "catalog", feed: true}), do: 3
  defp source_rank(%{provenance: "catalog", source_ref: "tariff:" <> _}), do: 3
  defp source_rank(%{provenance: "catalog"}), do: 4
  defp source_rank(row), do: Map.get(@provenance_rank, row.provenance, 9)

  defp sort_key(row, backend_id) do
    {
      if(row.backend_id == backend_id and not is_nil(backend_id), do: 0, else: 1),
      if(String.ends_with?(row.pattern, "*"), do: 1, else: 0),
      source_rank(row),
      # Newest effective_from first within the same provenance.
      -DateTime.to_unix(row.effective_from, :microsecond)
    }
  end
end
