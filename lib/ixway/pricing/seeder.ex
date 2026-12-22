defmodule Ixway.Pricing.Seeder do
  @moduledoc """
  Populates the effective-dated price table from the llm_db catalog
  (docs/architecture.md#usage-pricing-and-evidence).

  The catalog is a *source that fills* `price_rows`; the request path never
  consults llm_db. Seeding is idempotent and never rewrites history:

    * a rate identical to the currently-effective catalog row is left alone,
    * a changed rate closes the current row (`effective_to = now`) and inserts
      a fresh row with `effective_from = now`,
    * historical rows are never mutated or deleted.

  A model loads its standard request's projection (`CatalogRates.standard/1`,
  ADR-0277): explicit token rates, TTL-conditioned cache writes, a one-hour
  write the catalogue states as a multiple of input (recorded as derived in
  `source_ref`), and the per-call `web_search` fee. Billed-mode modifiers and
  other fees are set aside and named in the summary's `loaded_with`; length
  bands, unknown conditions and other currencies decline the entire model.
  Missing cache meters stay missing. A reviewed model replaces its current
  catalog facts, closing obsolete meters and legacy unscoped rows as well as
  changed rates. Operator overrides and other backends are untouched. `:rows`
  remains a patch seam.

  The normal task path seeds only catalog models that configured backends can
  serve and scopes every row to that backend. Provider identity therefore
  survives model-id collisions: two providers may both publish `model-x`
  without either one's rate pricing the other's traffic. Supplying the
  low-level `:providers` option retains the unscoped catalog seam used for
  explicit bulk imports and tests.
  """

  import Ecto.Query

  alias Ixway.Billing.Authority
  alias Ixway.Catalogue.Snapshots
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Pricing.CatalogRates
  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Refresh
  alias Ixway.Pricing.Table
  alias Ixway.Repo

  @provenance "catalog"

  @typedoc "One desired price fact, before effective dating is applied."
  @type row :: %{
          required(:pattern) => String.t(),
          required(:usage_type) => String.t(),
          required(:usd_per_million) => Decimal.t(),
          optional(:backend_id) => String.t() | nil,
          optional(:source_ref) => String.t() | nil
        }

  @typedoc """
  A loaded model's fees and the billed modes its rows do not price:
  `conditions` are `key:value` strings (`api:batch`, `inference_geo:us`).
  """
  @type loaded :: %{
          backend: String.t() | nil,
          model: String.t(),
          fees_metered: [String.t()],
          fees_unmetered: [String.t()],
          conditions: [String.t()]
        }

  @type summary :: %{
          inserted: non_neg_integer(),
          closed: non_neg_integer(),
          unchanged: non_neg_integer(),
          skipped: [map()],
          loaded_with: [loaded()]
        }

  @doc """
  Seeds the price table, refreshes the local ETS snapshot, and broadcasts
  `:pricing_refresh` so connected nodes reload theirs. When run from the
  `mix ixway.pricing.seed` task's own BEAM (unclustered, so the broadcast
  reaches nobody), serving nodes converge via the Table's periodic sweep.

  Options:

    * `:providers` — llm_db provider atoms to seed as unscoped catalog rows.
      By default, configured backends select their own logical provider's
      catalog and receive backend-scoped rows.
    * `:rows` — a list of `t:row/0` to apply instead of reading the catalog.
      This is the mechanics seam for tests; the effective-dating behavior is
      identical either way.
    * `:backends` — the backends a default run reviews, in place of the served
      registry's: a plan's preview of a topology it has not stored yet
      (`Ixway.Pricing.Refresh.preview/1`).
    * `:models` — `{backend_id | nil, model}` pairs for a scoped catalog review.
      Every reviewed pair is authoritative, including a model that is refused.
    * `:dry_run` — compute the same reconciliation without writing or refreshing.
    * `:now` — the effective timestamp (second precision) for closes and
      inserts. Defaults to `DateTime.utc_now(:second)`.
    * `:source` and `:actor_id` — how the run's one `price_seed` change-log
      row is attributed (ADR-0281 decision 5). Default `"internal"`, nil.

  Returns `{:ok, summary}` with counts of inserted, closed, and unchanged
  rows, or `{:error, changeset}` if a desired row fails `PriceRow` validation.
  """
  @spec run(opts :: keyword()) ::
          {:ok, summary()} | {:error, Ecto.Changeset.t() | :managed_pricing}
  def run(opts \\ []) when is_list(opts) do
    authorization =
      if Keyword.get(opts, :dry_run, false), do: :ok, else: Authority.legacy_write()

    with :ok <- authorization, do: run_authorized(opts)
  end

  defp run_authorized(opts) do
    now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now(:second) end)

    inputs =
      if opts[:catalogue_revision],
        do: Keyword.put(opts, :backends, Refresh.hosted_backends()),
        else: opts

    {rows, scopes, skipped, loaded} = plan(inputs)

    case Enum.find(rows, &(not valid_row?(&1, now))) do
      nil ->
        reconcile(rows, scopes, {skipped, loaded}, opts)

      invalid ->
        {:error, changeset(invalid, now)}
    end
  end

  @doc "The standard request's catalogue rows; a refused catalog model yields none."
  @spec model_rows(model :: map()) :: [row()]
  def model_rows(model) when is_map(model) do
    case CatalogRates.standard(model) do
      {:ok, standard} -> rate_rows(model, standard)
      {:error, _} -> []
    end
  end

  defp rate_rows(model, %{rates: rates, derived: derived}) do
    pattern = Map.get(model, :id) || Map.get(model, "id")
    ref = source_ref(model)

    for {meter, rate} <- Enum.sort(rates) do
      ref = if note = derived[meter], do: ref <> "; " <> note, else: ref
      %{pattern: pattern, usage_type: meter, usd_per_million: rate, source_ref: ref}
    end
  end

  defp plan(opts) do
    if Keyword.has_key?(opts, :rows) do
      {Keyword.fetch!(opts, :rows), MapSet.new(), [], []}
    else
      opts
      |> Keyword.get_lazy(:models, fn -> catalog_models(Keyword.get(opts, :providers), opts) end)
      |> Enum.group_by(fn {backend, model} -> {backend, model_id(model)} end)
      |> Enum.sort()
      |> Enum.reduce({[], initial_scopes(opts), [], []}, &review_group/2)
    end
  end

  defp initial_scopes(opts) do
    if Keyword.has_key?(opts, :models) or Keyword.has_key?(opts, :providers) do
      MapSet.new()
    else
      initial = if Keyword.has_key?(opts, :backends), do: [], else: [:all_scoped]

      backends(opts)
      |> Enum.reject(&is_nil(Backend.logical_provider(&1)))
      |> Enum.flat_map(fn backend ->
        [{:backend, backend.id} | Enum.map(Backend.models(backend), &{&1, nil})]
      end)
      |> Enum.into(MapSet.new(initial))
    end
  end

  defp review_group({{backend, id}, pairs}, {rows, scopes, skipped, loaded} = acc) do
    case Enum.uniq(pairs) do
      [pair] ->
        review_model(pair, acc)

      _ ->
        scopes = scopes |> MapSet.put({id, backend}) |> MapSet.put({id, nil})

        {rows, scopes,
         [%{backend: backend, model: id, reason: :ambiguous_catalog_model} | skipped], loaded}
    end
  end

  defp model_id(model), do: Map.get(model, :id) || Map.get(model, "id")

  defp review_model(
         {backend, %{id: id, catalogue_missing: true}},
         {rows, scopes, skipped, loaded}
       ) do
    scopes = scopes |> MapSet.put({id, backend}) |> MapSet.put({id, nil})

    {rows, scopes, [%{backend: backend, model: id, reason: :unknown_catalog_model} | skipped],
     loaded}
  end

  defp review_model({backend, model}, {rows, scopes, skipped, loaded}) do
    id = Map.get(model, :id) || Map.get(model, "id")
    # Old bulk imports were unscoped. Leaving them open would let a refused
    # backend-specific tariff fall through to yesterday's unconditional rate.
    scopes = scopes |> MapSet.put({id, backend}) |> MapSet.put({id, nil})

    case CatalogRates.standard(model) do
      {:ok, standard} ->
        desired = Enum.map(rate_rows(model, standard), &Map.put(&1, :backend_id, backend))
        {desired ++ rows, scopes, skipped, [loaded_entry(backend, id, standard) | loaded]}

      {:error, reason} ->
        {rows, scopes, [%{backend: backend, model: id, reason: reason} | skipped], loaded}
    end
  end

  defp loaded_entry(backend, id, %{rates: rates, set_aside: set_aside}) do
    %{
      backend: backend,
      model: id,
      fees_metered: for(meter <- ["web_search"], Map.has_key?(rates, meter), do: meter),
      fees_unmetered: for({:fee, name} <- set_aside, do: name),
      conditions: for({:mode, _, _} = mode <- set_aside, do: CatalogRates.condition_key(mode))
    }
  end

  defp catalog_models(nil, opts) do
    for backend <- backends(opts),
        provider = Backend.logical_provider(backend),
        not is_nil(provider),
        id <- Backend.served_models(backend) do
      model =
        case LLMDB.model(provider, id) do
          {:ok, %{id: ^id} = model} -> model
          _ -> %{id: id, catalogue_missing: true}
        end

      {backend.id, model}
    end
  end

  defp catalog_models(providers, _opts) when is_list(providers) do
    for provider <- providers, model <- LLMDB.models(provider), do: {nil, model}
  end

  # The backends a default run reviews: the served registry's, or `:backends`.
  defp backends(opts), do: Keyword.get_lazy(opts, :backends, &Registry.backends/0)

  defp source_ref(model) do
    facts = Map.take(model, [:pricing, :cost, :extra, "pricing", "cost", "extra"])
    revision = :crypto.hash(:sha256, :erlang.term_to_binary(facts)) |> Base.encode16(case: :lower)
    "llm_db #{Application.spec(:llm_db, :vsn) || "unknown"} (flat-v2 #{revision})"
  end

  ## Effective-dated application

  defp reconcile(rows, scopes, {skipped, loaded}, opts) do
    dry_run = Keyword.get(opts, :dry_run, false)

    # Serialize catalog reconciliation across nodes; reading and diffing belong
    # in the same transaction as writes. A second seed must see the first one.
    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(81473, 125)")

        validate_revision!(opts[:catalogue_revision])

        now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now(:second) end)
        current = current_catalog_rows(now)
        desired = Map.new(rows, &{row_key(&1), &1})

        {inserts, closes, unchanged} =
          Enum.reduce(desired, {[], [], 0}, &diff_row(&1, current, now, &2))

        scopes = disconnected_scopes(scopes, current, opts[:catalogue_revision])
        retired = retired_ids(current, desired, scopes)
        closes = Enum.uniq(closes ++ retired)

        persist_changes(inserts, closes, now, dry_run)

        summary = %{
          inserted: length(inserts),
          closed: length(closes),
          unchanged: unchanged,
          skipped: Enum.reverse(skipped),
          loaded_with: Enum.reverse(loaded)
        }

        unless dry_run, do: log_seed(summary, opts)
        summary
      end)

    case result do
      {:ok, summary} ->
        if not dry_run and summary.inserted + summary.closed > 0 do
          Table.refresh()
          Table.broadcast_refresh()
        end

        {:ok, summary}

      error ->
        error
    end
  end

  defp disconnected_scopes(scopes, _current, nil), do: scopes

  defp disconnected_scopes(scopes, current, _revision) do
    connected = MapSet.new(Registry.backends(), & &1.id)

    for {{_, _, backend}, _} <- current,
        not is_nil(backend),
        not MapSet.member?(connected, backend),
        reduce: scopes do
      result -> MapSet.put(result, {:backend, backend})
    end
  end

  defp validate_revision!(nil), do: :ok

  defp validate_revision!(revision) do
    unless revision == Refresh.revision() and Snapshots.claim_pricing() == :ok,
      do: Repo.rollback(:catalogue_changed)
  end

  # One change-log row per run (ADR-0281 decision 5): the counts, not the rows.
  defp log_seed(summary, opts) do
    Ixway.Changes.record!(
      %{
        subject_type: "price_seed",
        subject_id: "catalog",
        action: "seeded",
        after: %{
          "inserted" => summary.inserted,
          "closed" => summary.closed,
          "unchanged" => summary.unchanged,
          "refused" => length(summary.skipped)
        },
        source: Keyword.get(opts, :source, "internal")
      },
      Keyword.get(opts, :actor_id)
    )
  end

  defp persist_changes(_, _, _, true), do: :ok

  defp persist_changes(inserts, closes, now, false) do
    close_rows(closes, now)
    if inserts != [], do: Repo.insert_all(PriceRow, inserts)
  end

  defp diff_row({key, row}, current, now, {inserts, closes, unchanged}) do
    existing = Map.get(current, key, [])

    same =
      Enum.find(
        existing,
        &(Decimal.equal?(&1.usd_per_million, row.usd_per_million) and
            &1.source_ref == row[:source_ref])
      )

    if same do
      duplicate_ids = existing |> Enum.reject(&(&1.id == same.id)) |> Enum.map(& &1.id)
      {inserts, duplicate_ids ++ closes, unchanged + 1}
    else
      {[entry(row, now) | inserts], Enum.map(existing, & &1.id) ++ closes, unchanged}
    end
  end

  defp retired_ids(current, desired, scopes) do
    # An ID can disappear from a followed catalogue entirely. Its previously
    # scoped fact also identifies the legacy global fallback that must close.
    scopes =
      for {{pattern, _, backend}, _} <- current,
          not is_nil(backend) and reviewed?(scopes, pattern, backend),
          reduce: scopes do
        acc -> MapSet.put(acc, {pattern, nil})
      end

    for {key = {pattern, _, backend}, existing} <- current,
        reviewed?(scopes, pattern, backend),
        not Map.has_key?(desired, key),
        row <- existing,
        do: row.id
  end

  defp reviewed?(scopes, pattern, backend) do
    (not is_nil(backend) and MapSet.member?(scopes, :all_scoped)) or
      MapSet.member?(scopes, {pattern, backend}) or MapSet.member?(scopes, {:backend, backend})
  end

  defp row_key(row), do: {row.pattern, row.usage_type, Map.get(row, :backend_id)}

  defp current_catalog_rows(now) do
    Repo.all(
      from r in PriceRow,
        where:
          r.provenance == @provenance and
            (is_nil(r.source_ref) or not like(r.source_ref, "tariff:%")) and
            r.effective_from <= ^now and
            (is_nil(r.effective_to) or r.effective_to > ^now),
        order_by: [desc: r.effective_from, desc: r.id]
    )
    |> Enum.group_by(&row_key/1)
  end

  defp entry(row, now) do
    %{
      id: Ecto.UUID.generate(),
      pattern: row.pattern,
      usage_type: row.usage_type,
      usd_per_million: row.usd_per_million,
      effective_from: now,
      provenance: @provenance,
      source_ref: Map.get(row, :source_ref),
      backend_id: Map.get(row, :backend_id),
      inserted_at: now,
      updated_at: now
    }
  end

  defp close_rows([], _now), do: :ok

  defp close_rows(ids, now) do
    Repo.update_all(
      from(r in PriceRow, where: r.id in ^ids),
      set: [effective_to: now, updated_at: now]
    )

    :ok
  end

  defp valid_row?(row, now), do: changeset(row, now).valid?

  defp changeset(row, now) do
    PriceRow.changeset(%PriceRow{}, %{
      pattern: row.pattern,
      usage_type: row.usage_type,
      usd_per_million: row.usd_per_million,
      effective_from: now,
      provenance: @provenance,
      source_ref: Map.get(row, :source_ref),
      backend_id: Map.get(row, :backend_id)
    })
  end
end
