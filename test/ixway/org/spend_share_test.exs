defmodule Ixway.Org.SpendShareTest do
  use Ixway.DataCase, async: true, group: :org_fixture

  alias Ixway.Org
  alias Ixway.Org.{Gate, SpendShare}
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  setup do
    %{corpus: WorkforceCorpus.seed()}
  end

  defp filter(clauses \\ []) do
    Enum.reduce(clauses, Filter.new(:requests), &Filter.put(&2, &1))
    |> Map.put(:time_range, %{
      window: nil,
      from: DateTime.add(DateTime.utc_now(), -1, :day),
      to: DateTime.utc_now()
    })
  end

  test "person, unit, work and model parts conserve the selected request population", %{corpus: c} do
    for by <- [:people, :unit, :work, :model] do
      parts = SpendShare.read(filter(), by, %Gate{})
      assert Enum.sum_by(parts, & &1.requests) == 7, inspect(by)

      assert Decimal.equal?(
               Enum.reduce(parts, Decimal.new(0), &Decimal.add(&1.value, &2)),
               "0.70"
             )
    end

    people = SpendShare.read(filter([{:principal, :eq, c.ann.id}]), :people, %Gate{})
    assert [%{label: "Ann", requests: 2, target: {:principal, id}}] = people
    assert id == c.ann.id
  end

  test "selected unit roots do not reveal their ancestors", %{corpus: c} do
    parts = SpendShare.read(filter([{:org_unit, :eq, c.platform.id}]), :unit, %Gate{})
    assert [%{label: "Platform", requests: 3}] = parts
  end

  test "unit floor folds only undersized populations and people settings withhold names", %{
    corpus: c
  } do
    parts = SpendShare.read(filter(), :unit, %Gate{min_group_size: 3})
    assert Enum.any?(parts, &(&1.label == "Engineering" and &1.requests == 4))

    parts =
      SpendShare.read(filter([{:org_unit, :eq, c.platform.id}]), :unit, %Gate{min_group_size: 3})

    assert [%{label: "Units below group floor", requests: 3, target: nil}] = parts

    parts = SpendShare.read(filter(), :people, %Gate{individual_level: false})
    refute Enum.any?(parts, &(&1.label == "Ann"))
    assert Enum.any?(parts, &(&1.label == "People withheld" and &1.requests == 5))
  end

  test "hourly trends conserve each grouping and retain request filters", %{corpus: c} do
    for by <- [:model, :unit, :people, :work] do
      trend = SpendShare.trend(filter(), by, %Gate{})
      assert Enum.sum_by(trend.series, & &1.requests) == 7

      assert Decimal.equal?(
               Enum.reduce(trend.series, Decimal.new(0), &Decimal.add(&1.value, &2)),
               "0.70"
             )

      for series <- trend.series do
        assert Decimal.equal?(
                 Enum.reduce(
                   Enum.map(trend.axis, &Map.get(series.points, &1, Decimal.new(0))),
                   Decimal.new(0),
                   &Decimal.add/2
                 ),
                 series.value
               )
      end
    end

    scoped = SpendShare.trend(filter([{:principal, :eq, c.ann.id}]), :people, %Gate{})
    assert [%{label: "Ann", requests: 2}] = scoped.series

    hidden =
      SpendShare.trend(filter([{:org_unit, :eq, c.platform.id}]), :unit, %Gate{min_group_size: 3})

    assert [%{label: "Units below group floor", requests: 3}] = hidden.series
  end

  test "hourly trends never turn unpriced traffic into zero", %{corpus: c} do
    Repo.update_all(Ixway.Observe.RequestRecord, set: [cost_usd: nil, unpriced: true])
    trend = SpendShare.trend(filter([{:principal, :eq, c.ann.id}]), :model, %Gate{})
    assert Enum.all?(trend.series, &is_nil(&1.value))

    assert Enum.all?(trend.series, fn series ->
             Enum.all?(Map.values(series.points), &is_nil/1)
           end)
  end

  describe "totals/2" do
    test "bins every admitted request once, with empty bins a measured zero" do
      totals = SpendShare.totals(filter())

      # A one-day window bins by the hour, one bin per hour of the axis.
      assert totals.grain == :hour
      assert length(totals.buckets) == length(totals.axis)
      assert Enum.sum_by(totals.buckets, & &1.requests) == 7

      assert Decimal.equal?(
               totals.buckets |> Enum.map(& &1.cost_usd) |> Enum.reduce(&Decimal.add/2),
               "0.70"
             )

      assert %{cost_usd: zero, unpriced: 0} = Enum.find(totals.buckets, &(&1.requests == 0))
      assert Decimal.equal?(zero, 0)
    end

    test "a person clause keeps only that person's requests", %{corpus: c} do
      totals = SpendShare.totals(filter([{:principal, :eq, c.ann.id}]))
      assert Enum.sum_by(totals.buckets, & &1.requests) == 2

      priced = for %{requests: n, cost_usd: usd} <- totals.buckets, n > 0, do: usd
      assert Decimal.equal?(Enum.reduce(priced, &Decimal.add/2), "0.20")
    end

    test "a bin with nothing priced is unknown, never zero, and states its count" do
      Repo.update_all(Ixway.Observe.RequestRecord, set: [cost_usd: nil, unpriced: true])
      totals = SpendShare.totals(filter())

      busy = Enum.filter(totals.buckets, &(&1.requests > 0))
      assert busy != []
      assert Enum.all?(busy, &(is_nil(&1.cost_usd) and &1.unpriced == &1.requests))
    end

    test "a week bins by the day, and the read carries the caller's telemetry tag" do
      parent = self()
      handler = {__MODULE__, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _e, _m, meta, _c -> send(parent, {:options, meta[:options] || []}) end,
        nil
      )

      week = %{filter() | time_range: %{window: :week, from: nil, to: nil}}

      try do
        assert %{grain: :day} = SpendShare.totals(week, telemetry_options: [spend_history: true])
      after
        :telemetry.detach(handler)
      end

      assert_received {:options, [spend_history: true]}
    end
  end

  test "an all-unpriced population stays unknown", %{corpus: c} do
    Repo.update_all(Ixway.Observe.RequestRecord, set: [cost_usd: nil, unpriced: true])
    parts = SpendShare.read(filter([{:principal, :eq, c.ann.id}]), :people, %Gate{})
    assert [%{value: nil, unpriced: 2}] = parts
  end

  test "unattributed spend ranks last, never among the leaders", %{corpus: c} do
    # One expensive anonymous request that would otherwise top the ranking.
    insert_request!("anon-big", nil, "5.00", 30)

    parts = SpendShare.read(filter(), :people, %Gate{})
    assert %{label: "Unattributed", kind: :unattributed, target: nil} = List.last(parts)
    assert Enum.count(parts, &(&1.kind == :unattributed)) == 1

    units = SpendShare.read(filter(), :unit, %Gate{})
    assert %{kind: :unattributed} = List.last(units)

    assert Enum.any?(parts, &(&1.target == {:principal, c.ann.id}))
  end

  test "past ten people, the rest fold into Other people and Unattributed stays separate" do
    for n <- 1..11 do
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Person #{n}"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-p#{n}"})

      insert_request!("p#{n}", "acct-p#{n}", "0.50", n)
    end

    parts = SpendShare.read(filter(), :people, %Gate{})
    named = Enum.filter(parts, &match?({:principal, _}, &1.target))
    assert length(named) == 10

    tail = Enum.drop(parts, 10)
    assert [%{label: "Other people", kind: :other}, %{label: "Unattributed"}] = tail
    assert Enum.sum_by(parts, & &1.requests) == 18
  end

  test "Other people ranks after every named person even when it is the largest part" do
    for n <- 1..14 do
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Person #{n}"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-q#{n}"})

      insert_request!("q#{n}", "acct-q#{n}", "0.50", n)
    end

    parts = SpendShare.read(filter(), :people, %Gate{})
    other = Enum.find(parts, &(&1.kind == :other))
    assert Decimal.compare(other.value, Decimal.new("0.50")) == :gt

    {leaders, rest} = Enum.split(parts, 10)
    assert Enum.all?(leaders, &match?({:principal, _}, &1.target))
    assert [%{kind: :other} | _] = rest
  end

  defp insert_request!(tag, account, cost, minutes_ago) do
    at = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

    Repo.insert!(%Ixway.Observe.RequestRecord{
      account_uuid: account,
      status: "ok",
      http_status: 200,
      requested_model: "wf-model",
      resolved_model: "wf-model",
      backend_id: "alpha",
      ingress_dialect: "anthropic",
      egress_path: "passthrough",
      request_class: "main",
      requested_at: at,
      completed_at: at,
      cost_usd: Decimal.new(cost),
      usage: %{"input_tokens" => 100, "output_tokens" => 10},
      total_input_tokens: 100,
      idempotency_key: :crypto.hash(:sha256, "ss-#{tag}"),
      chain_id: "ss-chain-#{tag}",
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "ss-row-#{tag}"),
      hash_version: 1,
      inserted_at: at
    })
  end
end
