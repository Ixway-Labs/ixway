defmodule Ixway.Observe.SliceTest do
  @moduledoc """
  The fold-backed pages' query lane (ADR-0064 P3-A): which source
  answers a filtered figure, and that the rollup-served answer equals the
  raw one over the same rows, as the rollup-lane rule requires.

  The raw answer is forced by a bounded absolute range: a `to` bound needs
  a closing edge scan no rollup carries, so the detector routes every figure
  to raw rows. Seeding the same window with an open end then reads the same
  rows through the rollups, and the two must agree figure for figure.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Keys, Refusal}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Ledger, Slice}
  alias Ixway.Org
  alias Ixway.Pricing.Table
  alias Ixway.Query.Filter

  @priced "slice-priced-model"
  @free "slice-free-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @priced,
          usage_type: "input",
          usd_per_million: Decimal.new(3),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @priced,
          usage_type: "output",
          usd_per_million: Decimal.new(15),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    Table.refresh()
    :ok
  end

  describe "lanes/2 — the detector" do
    test "no clauses: the ledger buckets answer the headline, the spend partitions the slices" do
      lanes = Slice.lanes(window(:week))

      assert lanes == %{
               summary: :ledger,
               hourly: :ledger,
               models: :ledger,
               keys: :spend,
               identities: :spend
             }
    end

    test "model and backend clauses are ledger-servable; the slices under them are not" do
      lanes =
        window(:week)
        |> Filter.put({:model, :in, ["a", "b"]})
        |> Filter.put({:backend, :neq, "x"})
        |> Slice.lanes()

      assert lanes == %{
               summary: :ledger,
               hourly: :ledger,
               models: :ledger,
               keys: :raw,
               identities: :raw
             }
    end

    test "key, user, person and unit clauses are answered from the identity partition" do
      for leaf <- [
            {:key, :eq, "k"},
            {:user, :exists, true},
            {:principal, :in, [Ecto.UUID.generate()]},
            {:org_unit, :eq, Ecto.UUID.generate()}
          ] do
        lanes = window(:month) |> Filter.put(leaf) |> Slice.lanes()

        assert lanes == %{
                 summary: :spend,
                 hourly: :spend,
                 models: :raw,
                 keys: :spend,
                 identities: :spend
               },
               "#{inspect(leaf)} should read the identity partition"
      end
    end

    test "a class clause, a crossed pair, a text match, a bounded range, or a tree go raw" do
      raw = %{summary: :raw, hourly: :raw, models: :raw, keys: :raw, identities: :raw}

      assert window(:week) |> Filter.put({:request_class, :nin, ["main"]}) |> Slice.lanes() == raw

      assert window(:week)
             |> Filter.put({:model, :eq, "a"})
             |> Filter.put({:key, :eq, "k"})
             |> Slice.lanes() == raw

      assert window(:week) |> Filter.put({:model, :contains, "opus"}) |> Slice.lanes() == raw

      now = DateTime.utc_now()

      bounded = %{
        Filter.new(:requests)
        | time_range: %{window: nil, from: DateTime.add(now, -1, :day), to: now}
      }

      assert Slice.lanes(bounded) == raw

      tree = %{
        Filter.new(:requests)
        | where: {:or, [{:model, :eq, "a"}, {:backend, :eq, "b"}]}
      }

      assert Slice.lanes(tree) == raw
    end

    test "rollup_served?/1 is true only when no figure went raw" do
      assert Slice.rollup_served?(Slice.lanes(window(:week)))

      refute Slice.rollup_served?(
               window(:week)
               |> Filter.put({:model, :eq, "a"})
               |> Slice.lanes()
             )
    end
  end

  describe "read/2 — the rollup lanes agree with the raw rows" do
    setup do
      now = DateTime.utc_now()
      key_a = new_key!("slice-a")
      key_b = new_key!("slice-b")

      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Slice Person"})

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "account_uuid", value: "acct-1"})

      two_hours = DateTime.add(now, -7200, :second)
      thirty_min = DateTime.add(now, -1800, :second)

      # Key A / user 1 / priced model / backend alpha, two hours back.
      settle!(key: key_a, account_uuid: "acct-1", model: @priced, backend: "alpha", at: two_hours)
      # Key A / user 2 / free model (unpriced) / backend beta, in the edge hour.
      settle!(key: key_a, account_uuid: "acct-2", model: @free, backend: "beta", at: thirty_min)
      # Key B / no user / priced / alpha, in the edge hour.
      settle!(key: key_b, model: @priced, backend: "alpha", at: thirty_min)
      # No key, no user: the row every slice is most likely to lose.
      settle!(model: @priced, backend: "beta", at: two_hours)

      Observe.sync()

      %{now: now, key_a: key_a, key_b: key_b, person: person}
    end

    test "unfiltered: ledger and spend partitions equal the raw aggregate", %{now: now} do
      assert_agree(window(:day), now)
    end

    test "a model clause: the ledger lane equals the raw lane", %{now: now} do
      assert_agree(Filter.put(window(:day), {:model, :eq, @priced}), now)
      assert_agree(Filter.put(window(:day), {:model, :neq, @priced}), now)
      assert_agree(Filter.put(window(:day), {:backend, :in, ["alpha"]}), now)
    end

    test "a key clause: the identity partition equals the raw lane", %{now: now, key_a: key_a} do
      filter = Filter.put(window(:day), {:key, :eq, key_a.name})
      snapshot = assert_agree(filter, now)

      assert snapshot.summary.requests == 2
      assert [%{label: label}] = snapshot.keys
      assert label == key_a.name
    end

    test "a keyless clause matches the request that carried none", %{now: now} do
      snapshot = assert_agree(Filter.put(window(:day), {:key, :exists, false}), now)
      assert snapshot.summary.requests == 1
      assert [%{label: "unattributed"}] = snapshot.keys
    end

    test "a person clause resolves the composite at read time", %{now: now, person: person} do
      snapshot = assert_agree(Filter.put(window(:day), {:principal, :eq, person.id}), now)
      assert snapshot.summary.requests == 1
      assert snapshot.lanes.summary == :spend

      rest =
        assert_agree(Filter.put(window(:day), {:principal, :eq, Org.unattributed_value()}), now)

      assert rest.summary.requests == 3
    end

    test "facet counts are window-scoped and never narrowed by the other clauses", %{
      now: now,
      key_a: key_a,
      key_b: key_b
    } do
      filter = Filter.put(window(:day), {:model, :eq, @free})
      counts = Ledger.facet_counts(filter, [:key, :model, :backend, :request_class])

      assert counts.model == %{@priced => 3, @free => 1}
      assert counts.backend == %{"alpha" => 2, "beta" => 2}
      assert counts.key == %{key_a.name => 2, key_b.name => 1}
      # Nothing for a field outside the facet set, and the window cuts.
      assert Ledger.facet_counts(filter, [:user]) == %{}

      hour = %{Filter.new(:requests) | time_range: %{window: :hour, from: nil, to: nil}}

      assert Ledger.facet_counts(hour, [:model]).model == %{
               @priced => 1,
               @free => 1
             }

      _ = now
    end

    test "an unpriced-only slice stays nil, never $0", %{now: now} do
      snapshot = Slice.read(Filter.put(window(:day), {:model, :eq, @free}), now: now)
      assert snapshot.summary.requests == 1
      assert snapshot.summary.unpriced == 1
      assert is_nil(snapshot.summary.cost_usd)
    end
  end

  describe "previous_summary/2 — the window before, for a tile's delta" do
    setup do
      now = DateTime.utc_now()
      # One priced request in the current day, two in the day before it, one
      # older still that neither window may count, and one unpriced request in
      # the previous day under its own model.
      settle!(model: @priced, backend: "alpha", at: DateTime.add(now, -2, :hour))
      settle!(model: @priced, backend: "alpha", at: DateTime.add(now, -30, :hour))
      settle!(model: @priced, backend: "beta", at: DateTime.add(now, -40, :hour))
      settle!(model: @priced, backend: "alpha", at: DateTime.add(now, -50, :hour))
      settle!(model: @free, backend: "alpha", at: DateTime.add(now, -36, :hour))
      Observe.sync()
      %{now: now}
    end

    test "an open window is the difference of two rollup reads and equals the raw rows",
         %{now: now} do
      filter = Filter.put(window(:day), {:model, :eq, @priced})
      assert Slice.lane(:summary, filter, now) == :ledger

      previous = Slice.previous_summary(filter, now: now)

      bounded = %{
        filter
        | time_range: %{
            window: nil,
            from: DateTime.add(now, -2, :day),
            to: DateTime.add(now, -1, :day)
          }
      }

      raw = Slice.read(bounded, now: now, figures: [:summary]).summary

      assert previous.requests == 2
      assert previous.unpriced == 0
      assert previous.requests == raw.requests
      assert Decimal.equal?(previous.cost_usd, raw.cost_usd)
    end

    test "unfiltered, the previous day's unpriced request is counted, not costed", %{now: now} do
      previous = Slice.previous_summary(window(:day), now: now)

      assert previous.requests == 3
      assert previous.unpriced == 1
      assert Decimal.gt?(previous.cost_usd, 0)
    end

    test "a filter the rollups cannot answer reads the bounded window raw", %{now: now} do
      filter = Filter.put(window(:day), {:model, :contains, "slice-priced"})
      assert Slice.lane(:summary, filter, now) == :raw

      assert %{requests: 2, unpriced: 0} = Slice.previous_summary(filter, now: now)
    end

    test "an unbounded window has no previous" do
      assert Slice.previous_summary(window(:all)) == nil
      assert Slice.previous_summary(Filter.new(:requests)) == nil
    end
  end

  describe "read/2 — policy refusals" do
    setup do
      now = DateTime.utc_now()
      key_a = new_key!("slice-refused-a")
      key_b = new_key!("slice-refused-b")
      two_hours = DateTime.add(now, -7200, :second)
      thirty_min = DateTime.add(now, -1800, :second)

      # A rate refusal in a whole bucket and a budget refusal in the edge hour,
      # recorded as the gateway records them: no model resolved, no backend.
      settle_refusal!(key_a, two_hours, Refusal.rate_error(key_a, :rpm, "rpm used"))

      settle_refusal!(key_b, thirty_min, %{
        "type" => "permission_error",
        "dimension" => "budget",
        "cause" => "would_exceed"
      })

      # A backend failure: not ok, not refused.
      settle!(
        key: key_a,
        model: @priced,
        backend: "alpha",
        at: two_hours,
        status: :upstream_error,
        http_status: 502
      )

      settle!(key: key_b, model: @priced, backend: "alpha", at: thirty_min)
      Observe.sync()

      %{now: now, key_a: key_a}
    end

    test "unfiltered, they are a subset of errors in every lane", %{now: now} do
      snapshot = assert_agree(window(:day), now)
      assert %{requests: 4, errors: 3, refused: 2} = snapshot.summary
    end

    test "a key clause counts the key's own", %{now: now, key_a: key_a} do
      snapshot = assert_agree(Filter.put(window(:day), {:key, :eq, key_a.name}), now)
      assert snapshot.lanes.summary == :spend
      assert %{requests: 2, errors: 2, refused: 1} = snapshot.summary
    end

    test "a model clause reads them from the ledger buckets", %{now: now} do
      snapshot = assert_agree(Filter.put(window(:day), {:model, :exists, false}), now)
      assert snapshot.lanes.summary == :ledger
      assert %{requests: 2, errors: 2, refused: 2} = snapshot.summary
    end
  end

  # The same rows read twice: through the rollups with an open end, and
  # through raw rows with a bounded range that ends after every row.
  defp assert_agree(filter, now) do
    rolled = Slice.read(filter, now: now)
    refute Enum.all?(Map.values(rolled.lanes), &(&1 == :raw)), "expected a rollup lane"

    {from, nil} = Filter.time_bounds(filter, now)

    raw =
      Slice.read(
        %{filter | time_range: %{window: nil, from: from, to: DateTime.add(now, 1, :hour)}},
        now: now
      )

    assert Enum.all?(Map.values(raw.lanes), &(&1 == :raw))

    # The ledger buckets carry no baseline cost (nothing draws one); every
    # figure the pages state is compared.
    assert summary(rolled) == summary(raw)
    # Ties in the spend ordering are not a contract, so rows compare as sets.
    assert Enum.sort(Enum.map(rolled.models, &normalize/1)) ==
             Enum.sort(Enum.map(raw.models, &normalize/1))

    assert slices(rolled.keys) == slices(raw.keys)
    assert slices(rolled.identities) == slices(raw.identities)
    assert rolled.hourly == raw.hourly

    rolled
  end

  defp summary(snapshot),
    do: snapshot.summary |> Map.drop([:from, :baseline_cost_usd]) |> normalize()

  @compared [
    :value,
    :label,
    :requests,
    :errors,
    :refused,
    :unpriced,
    :baseline_unpriced,
    :interrupted,
    :cost_usd,
    :saving_usd,
    :input_tokens,
    :output_tokens
  ]

  defp slices(slices),
    do: slices |> Enum.map(&(&1 |> Map.take(@compared) |> normalize())) |> Enum.sort()

  defp normalize(map) do
    Map.new(map, fn
      {key, %Decimal{} = value} -> {key, Decimal.to_string(Decimal.normalize(value), :normal)}
      {key, value} -> {key, value}
    end)
  end

  defp window(preset),
    do: %{Filter.new(:requests) | time_range: %{window: preset, from: nil, to: nil}}

  defp new_key!(name) do
    {:ok, key, _token} = Keys.create_key(%{name: "#{name}-#{System.unique_integer([:positive])}"})
    key
  end

  defp settle!(opts) do
    model = Keyword.fetch!(opts, :model)
    at = Keyword.fetch!(opts, :at)

    envelope = %Envelope{
      key: opts[:key],
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "slice-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header",
        account_uuid: opts[:account_uuid]
      },
      request_body: ~s({"model":"#{model}","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":100,"output_tokens":10}}),
      requested_model: model,
      resolved_model: model,
      backend_id: Keyword.fetch!(opts, :backend),
      egress_path: :passthrough
    }

    Observe.emit(struct!(envelope, Keyword.take(opts, [:status, :http_status])))
  end

  defp settle_refusal!(key, at, error) do
    Observe.emit(%Envelope{
      key: key,
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :gateway_error,
      http_status: 429,
      error: error,
      stream: false,
      session: %{
        id: "slice-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      request_body: ~s({"model":"#{@priced}","messages":[]}),
      requested_model: @priced
    })
  end
end
