defmodule Ixway.Pricing.TableCoherenceTest do
  # The pricing snapshot is global (named ETS + :persistent_term) and these
  # tests message the named Table process directly, so the module cannot be
  # async.
  use Ixway.DataCase, async: false

  alias Ixway.Pricing.PriceRow
  alias Ixway.Pricing.Table

  @at ~U[2026-06-01 00:00:00Z]

  describe "put_rows/1" do
    test "broadcasts :pricing_refresh with the local node as origin" do
      :ok = Phoenix.PubSub.subscribe(Ixway.PubSub, Table.topic())

      {:ok, 1} =
        Table.put_rows([
          %{
            pattern: "coherence-broadcast-model",
            usage_type: "input",
            usd_per_million: Decimal.new("1.00"),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "override",
            source_ref: "coherence-test"
          }
        ])

      origin = node()
      assert_receive {Table, ^origin, :pricing_refresh}
    end
  end

  describe ":pricing_refresh handling" do
    test "a remote-origin announcement reloads the snapshot" do
      # Flush any stale snapshot, then insert without refreshing: only the
      # delivered broadcast may make the row visible.
      :ok = Table.refresh()
      insert_row!("coherence-remote-model")

      assert Table.resolve("coherence-remote-model", "input", @at, nil) == :unpriced

      send(table_pid(), {Table, :other@nowhere, :pricing_refresh})
      _ = :sys.get_state(Table)

      assert {:ok, price} = Table.resolve("coherence-remote-model", "input", @at, nil)
      assert Decimal.compare(price.usd_per_million, Decimal.new("3.00")) == :eq
    end

    test "a local-origin announcement does not reload (the writer already did)" do
      :ok = Table.refresh()
      insert_row!("coherence-local-model")

      send(table_pid(), {Table, node(), :pricing_refresh})
      _ = :sys.get_state(Table)

      assert Table.resolve("coherence-local-model", "input", @at, nil) == :unpriced
    end
  end

  describe ":sweep" do
    test "reloads the snapshot and re-arms the timer" do
      pid = table_pid()
      on_exit(&disarm_sweep/0)

      %{sweep_ref: ref_before} = :sys.get_state(pid)

      :ok = Table.refresh()
      insert_row!("coherence-sweep-model")
      assert Table.resolve("coherence-sweep-model", "input", @at, nil) == :unpriced

      send(pid, :sweep)
      %{sweep_ref: ref_after} = :sys.get_state(pid)

      assert {:ok, _price} = Table.resolve("coherence-sweep-model", "input", @at, nil)
      assert is_reference(ref_after)
      refute ref_after == ref_before
      assert is_integer(Process.read_timer(ref_after))
    end
  end

  defp table_pid, do: Process.whereis(Table)

  # The sweep timer armed by the test must not outlive it: the test env runs
  # with sweeps disabled, and a stray :sweep firing mid-suite would hit the
  # Repo with no sandbox owner.
  defp disarm_sweep do
    case Process.whereis(Table) do
      nil ->
        :ok

      pid ->
        case :sys.get_state(pid) do
          %{sweep_ref: ref} when is_reference(ref) -> Process.cancel_timer(ref)
          _state -> :ok
        end
    end
  end

  defp insert_row!(pattern) do
    now = DateTime.utc_now(:second)

    {1, _} =
      Repo.insert_all(PriceRow, [
        %{
          id: Ecto.UUID.generate(),
          pattern: pattern,
          usage_type: "input",
          usd_per_million: Decimal.new("3.00"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog",
          inserted_at: now,
          updated_at: now
        }
      ])

    :ok
  end
end
