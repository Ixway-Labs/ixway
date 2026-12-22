defmodule Ixway.Pricing.TableTest do
  # The ETS snapshot is global; each test refreshes it from its own
  # sandboxed rows, so the module cannot be async.
  use Ixway.DataCase, async: false

  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Table

  @from ~U[2026-01-01 00:00:00Z]

  setup do
    exact = :ets.tab2list(:ixway_pricing_exact)
    wildcards = :persistent_term.get({Table, :wildcards}, %{})

    on_exit(fn ->
      :ets.delete_all_objects(:ixway_pricing_exact)
      :ets.insert(:ixway_pricing_exact, exact)
      :persistent_term.put({Table, :wildcards}, wildcards)
    end)

    :ok
  end

  describe "effective dating" do
    setup do
      seed_rows!([
        %{
          pattern: "table-dated-model",
          usage_type: "input",
          usd_per_million: Decimal.new("10.00"),
          effective_from: ~U[2025-01-01 00:00:00Z],
          effective_to: @from
        },
        %{
          pattern: "table-dated-model",
          usage_type: "input",
          usd_per_million: Decimal.new("8.00"),
          effective_from: @from
        }
      ])

      :ok
    end

    test "resolves the row in force at a historical timestamp" do
      assert {:ok, price} =
               Table.resolve("table-dated-model", "input", ~U[2025-06-01 00:00:00Z], nil)

      assert_usd(price.usd_per_million, "10.00")
    end

    test "resolves the open-ended row after the changeover" do
      assert {:ok, price} =
               Table.resolve("table-dated-model", "input", ~U[2026-06-01 00:00:00Z], nil)

      assert_usd(price.usd_per_million, "8.00")
    end

    test "effective_from is inclusive and effective_to is exclusive" do
      # Exactly at the changeover instant the new row is in force.
      assert {:ok, price} = Table.resolve("table-dated-model", "input", @from, nil)
      assert_usd(price.usd_per_million, "8.00")

      assert {:ok, oldest} =
               Table.resolve("table-dated-model", "input", ~U[2025-01-01 00:00:00Z], nil)

      assert_usd(oldest.usd_per_million, "10.00")
    end

    test "no row in force means :unpriced, not a nearby row" do
      assert Table.resolve("table-dated-model", "input", ~U[2024-06-01 00:00:00Z], nil) ==
               :unpriced
    end
  end

  describe "provenance ordering" do
    test "negotiated > override > amortized > catalog at equal effective_from" do
      seed_rows!([
        row("table-prov-model", "input", "10.00", provenance: "catalog"),
        row("table-prov-model", "input", "9.00", provenance: "amortized"),
        row("table-prov-model", "input", "8.00", provenance: "override"),
        row("table-prov-model", "input", "7.00", provenance: "negotiated")
      ])

      assert {:ok, price} = Table.resolve("table-prov-model", "input", at(), nil)
      assert price.provenance == "negotiated"
      assert_usd(price.usd_per_million, "7.00")
    end

    test "an override beats the catalog row it corrects" do
      seed_rows!([
        row("table-override-model", "input", "10.00", provenance: "catalog"),
        row("table-override-model", "input", "8.00", provenance: "override")
      ])

      assert {:ok, price} = Table.resolve("table-override-model", "input", at(), nil)
      assert price.provenance == "override"
      assert_usd(price.usd_per_million, "8.00")
    end

    test "a negotiated rate beats a newer catalog row within the same tier" do
      # Provenance precedes recency: a negotiated rate is what the customer
      # actually pays, and a catalog repricing must not displace it.
      seed_rows!([
        row("table-newer-model", "input", "5.00",
          provenance: "negotiated",
          effective_from: ~U[2026-01-01 00:00:00Z]
        ),
        row("table-newer-model", "input", "6.00",
          provenance: "catalog",
          effective_from: ~U[2026-02-01 00:00:00Z]
        )
      ])

      assert {:ok, price} = Table.resolve("table-newer-model", "input", at(), nil)
      assert price.provenance == "negotiated"
      assert_usd(price.usd_per_million, "5.00")
    end
  end

  describe "pattern specificity and backend scoping" do
    test "an exact pattern beats a wildcard that also matches" do
      seed_rows!([
        row("table-spec-model-a", "input", "5.00"),
        row("table-spec-*", "input", "7.00")
      ])

      assert {:ok, exact} = Table.resolve("table-spec-model-a", "input", at(), nil)
      assert_usd(exact.usd_per_million, "5.00")

      assert {:ok, wild} = Table.resolve("table-spec-model-b", "input", at(), nil)
      assert_usd(wild.usd_per_million, "7.00")

      assert Table.resolve("unrelated-model", "input", at(), nil) == :unpriced
    end

    test "a backend-scoped row applies only to its backend" do
      seed_rows!([
        row("table-backend-model", "input", "5.00"),
        row("table-backend-model", "input", "4.00", backend_id: "backend-a")
      ])

      assert {:ok, scoped} = Table.resolve("table-backend-model", "input", at(), "backend-a")
      assert_usd(scoped.usd_per_million, "4.00")

      assert {:ok, unscoped} = Table.resolve("table-backend-model", "input", at(), nil)
      assert_usd(unscoped.usd_per_million, "5.00")

      assert {:ok, other} = Table.resolve("table-backend-model", "input", at(), "backend-b")
      assert_usd(other.usd_per_million, "5.00")
    end

    test "a backend-scoped wildcard beats an unscoped exact pattern" do
      seed_rows!([
        row("table-tier-model", "input", "5.00"),
        row("table-tier-*", "input", "3.00", backend_id: "backend-a")
      ])

      assert {:ok, scoped} = Table.resolve("table-tier-model", "input", at(), "backend-a")
      assert_usd(scoped.usd_per_million, "3.00")

      assert {:ok, unscoped} = Table.resolve("table-tier-model", "input", at(), nil)
      assert_usd(unscoped.usd_per_million, "5.00")
    end
  end

  describe "wildcard candidates" do
    # These pin resolve/4's observable behavior across the prepared-list
    # wildcard cache: selection rules must not move when the storage does.

    test "provenance ordering holds among wildcard rows" do
      seed_rows!([
        row("table-wildprov-*", "input", "9.00", provenance: "catalog"),
        row("table-wildprov-*", "input", "6.00", provenance: "negotiated")
      ])

      assert {:ok, price} = Table.resolve("table-wildprov-model", "input", at(), nil)
      assert price.provenance == "negotiated"
      assert_usd(price.usd_per_million, "6.00")
    end

    test "effective dating still filters wildcard rows" do
      seed_rows!([
        row("table-wilddate-*", "input", "9.00",
          effective_from: ~U[2025-01-01 00:00:00Z],
          effective_to: @from
        ),
        row("table-wilddate-*", "input", "7.00", effective_from: @from)
      ])

      assert {:ok, old} =
               Table.resolve("table-wilddate-model", "input", ~U[2025-06-01 00:00:00Z], nil)

      assert_usd(old.usd_per_million, "9.00")

      assert {:ok, current} = Table.resolve("table-wilddate-model", "input", at(), nil)
      assert_usd(current.usd_per_million, "7.00")
    end

    # A settled request whose model never resolved prices as nothing. It used
    # to raise out of `String.starts_with?/2` whenever any wildcard row was
    # loaded, which took settlement down with it.
    test "a request with no model is unpriced while a wildcard row exists" do
      seed_rows!([row("table-wildnil-*", "input", "5.00")])

      assert Table.resolve(nil, "input", at(), nil) == :unpriced
    end

    test "recency breaks equal-provenance ties regardless of prefix length" do
      seed_rows!([
        row("table-wildtie-*", "input", "4.00", effective_from: ~U[2026-02-01 00:00:00Z]),
        row("table-wildtie-a-*", "input", "8.00", effective_from: ~U[2026-01-01 00:00:00Z])
      ])

      assert {:ok, price} = Table.resolve("table-wildtie-a-model", "input", at(), nil)
      assert_usd(price.usd_per_million, "4.00")
    end
  end

  describe "refresh/0" do
    test "rows inserted after the last refresh stay invisible until refresh" do
      # Flush any stale snapshot from earlier tests, then insert without
      # refreshing: the snapshot must not see the row yet.
      :ok = Table.refresh()
      insert_rows!([row("table-refresh-model", "input", "2.00")])

      assert Table.resolve("table-refresh-model", "input", at(), nil) == :unpriced

      :ok = Table.refresh()

      assert {:ok, price} = Table.resolve("table-refresh-model", "input", at(), nil)
      assert_usd(price.usd_per_million, "2.00")
    end

    # The sweep reloads every ~60s on every node. It used to empty the table
    # and *then* query Postgres, so a settlement resolving a price while that
    # query ran read :unpriced (or a wildcard rate) into the ledger, and a
    # request-path budget estimate read zero.
    @tag :regression
    test "a reader during the reload's own query still resolves the previous snapshot" do
      seed_rows!([row("table-reload-gap-model", "input", "2.00")])

      handler = "pricing-reload-gap-#{inspect(make_ref())}"

      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        &__MODULE__.resolve_during_reload/4,
        %{test: self(), table: Process.whereis(Table), at: at()}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      :ok = Table.refresh()

      assert_receive {:during_reload, {:ok, price}}
      assert_usd(price.usd_per_million, "2.00")
    end

    test "a row gone from Postgres is gone from the snapshot after the next reload" do
      seed_rows!([row("table-reload-stale-model", "input", "2.00")])
      assert {:ok, _price} = Table.resolve("table-reload-stale-model", "input", at(), nil)

      Repo.delete_all(from p in PriceRow, where: p.pattern == "table-reload-stale-model")
      :ok = Table.refresh()

      assert Table.resolve("table-reload-stale-model", "input", at(), nil) == :unpriced
    end
  end

  @doc false
  # Runs inside the Table process, after its reload query returned and before
  # the snapshot is rebuilt from the rows — the window the old reload left empty.
  def resolve_during_reload(_event, _measurements, %{source: "price_rows"}, config) do
    if self() == config.table do
      send(
        config.test,
        {:during_reload, Table.resolve("table-reload-gap-model", "input", config.at, nil)}
      )
    end
  end

  def resolve_during_reload(_event, _measurements, _metadata, _config), do: :ok

  defp at, do: ~U[2026-06-01 00:00:00Z]

  defp row(pattern, usage_type, rate, opts \\ []) do
    %{
      pattern: pattern,
      usage_type: usage_type,
      usd_per_million: Decimal.new(rate),
      effective_from: Keyword.get(opts, :effective_from, @from),
      effective_to: Keyword.get(opts, :effective_to),
      provenance: Keyword.get(opts, :provenance, "catalog"),
      backend_id: Keyword.get(opts, :backend_id)
    }
  end

  # Insert + refresh split so the refresh/0 test can observe snapshot
  # staleness; the other tests want both at once.
  defp seed_rows!(rows) do
    insert_rows!(rows)
    :ok = Table.refresh()
  end

  defp insert_rows!(rows) do
    now = DateTime.utc_now(:second)

    entries =
      Enum.map(rows, fn row ->
        Map.merge(
          %{id: Ecto.UUID.generate(), provenance: "catalog", inserted_at: now, updated_at: now},
          row
        )
      end)

    {_count, _} = Repo.insert_all(PriceRow, entries)
    :ok
  end

  defp assert_usd(%Decimal{} = actual, expected) do
    assert Decimal.compare(actual, Decimal.new(expected)) == :eq,
           "expected USD #{expected}, got #{actual}"
  end
end
