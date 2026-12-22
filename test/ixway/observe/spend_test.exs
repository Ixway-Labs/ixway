defmodule Ixway.Observe.SpendTest do
  @moduledoc """
  The spend report's first claim: **rollups conserve**. Spend sliced by any dimension
  must sum to the same ledger it was sliced from, which is the property that
  makes "spend by user" an answer a CFO can check rather than a number a
  dashboard asserts.

  The raw aggregates live here, in the test, so the bucket writer cannot drift
  in lockstep with its own expectations — the same reason
  `Ixway.Observe.RollupsTest` keeps its raw queries local.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Keys, Refusal}
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Ledger, RequestRecord, Spend}
  alias Ixway.Pricing.Table

  @priced_model "spend-priced-model"
  @free_model "spend-free-model"

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @priced_model,
          usage_type: "input",
          usd_per_million: Decimal.new(3),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @priced_model,
          usage_type: "output",
          usd_per_million: Decimal.new(15),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
  end

  defp settle!(attrs) do
    {session_attrs, attrs} = Keyword.split(attrs, [:account_uuid, :device_id])

    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session:
        Map.merge(
          %{
            id: "spend-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          Map.new(session_attrs)
        ),
      request_body: ~s({"model":"spend","messages":[]}),
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  defp new_key!(name) do
    {:ok, key, _token} =
      Keys.create_key(%{name: "#{name}-#{System.unique_integer([:positive])}"})

    key
  end

  # Two keys, two users, two models, two backends, spread over three hour
  # buckets — plus the rows that make conservation hard: one with no key, one
  # with no user, one unpriced, and one carrying no usage at all.
  defp settle_corpus!(now) do
    key_a = new_key!("spend-key-a")
    key_b = new_key!("spend-key-b")

    two_hours = DateTime.add(now, -7200, :second)
    one_hour = DateTime.add(now, -4200, :second)

    settle!(
      requested_at: two_hours,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-x",
      key: key_a,
      account_uuid: "user-1",
      usage_override: %{"input_tokens" => 1000, "output_tokens" => 200}
    )

    settle!(
      requested_at: two_hours,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-y",
      key: key_b,
      account_uuid: "user-2",
      usage_override: %{"input_tokens" => 500, "output_tokens" => 100}
    )

    # Unpriced model: contributes a request to every dimension and no cost.
    settle!(
      requested_at: one_hour,
      requested_model: @free_model,
      resolved_model: @free_model,
      backend_id: "backend-y",
      key: key_a,
      account_uuid: "user-1",
      usage_override: %{"input_tokens" => 50, "output_tokens" => 5}
    )

    # No key and no user — the rows that a naive GROUP BY drops on the floor.
    settle!(
      requested_at: one_hour,
      requested_model: @priced_model,
      resolved_model: @priced_model,
      backend_id: "backend-x",
      usage_override: %{"input_tokens" => 10, "output_tokens" => 2}
    )

    # No usage, no model, no backend, and an error status.
    settle!(
      requested_at: DateTime.add(now, -30, :second),
      requested_model: @free_model,
      resolved_model: nil,
      backend_id: nil,
      key: key_b,
      status: :gateway_error,
      http_status: 529
    )

    Observe.sync()

    %{key_a: key_a, key_b: key_b}
  end

  defp raw_totals(from) do
    Repo.one(
      from r in RequestRecord,
        where: r.requested_at >= ^from,
        select: %{
          requests: count(r.id),
          errors: filter(count(r.id), r.status != "ok"),
          unpriced: filter(count(r.id), r.unpriced),
          cost_usd: sum(r.cost_usd),
          input_tokens: sum(fragment("(?->>'input_tokens')::bigint", r.usage)),
          output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage))
        }
    )
  end

  defp sum_decimal(rows, field) do
    rows
    |> Enum.map(&Map.fetch!(&1, field))
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      values -> Enum.reduce(values, Decimal.new(0), &Decimal.add/2)
    end
  end

  defp sum_int(rows, field), do: rows |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  defp assert_decimal_equal(nil, nil), do: :ok

  defp assert_decimal_equal(%Decimal{} = actual, %Decimal{} = expected) do
    assert Decimal.compare(actual, expected) == :eq, "expected #{expected}, got #{actual}"
  end

  defp assert_decimal_equal(actual, expected) do
    flunk("nil/non-nil mismatch: got #{inspect(actual)}, expected #{inspect(expected)}")
  end

  # Decimal sums that are numerically equal can carry different exponents
  # depending on how many increments produced them, so slices are compared
  # field by field rather than with `==`.
  defp assert_rows_equal(actual, expected) do
    assert Enum.map(actual, & &1.value) == Enum.map(expected, & &1.value)

    for {actual_row, expected_row} <- Enum.zip(actual, expected) do
      assert actual_row.requests == expected_row.requests
      assert actual_row.errors == expected_row.errors
      assert actual_row.unpriced == expected_row.unpriced
      assert_decimal_equal(actual_row.cost_usd, expected_row.cost_usd)
      assert_decimal_equal(actual_row.saving_usd, expected_row.saving_usd)
      assert_decimal_equal(actual_row.input_tokens, expected_row.input_tokens)
      assert_decimal_equal(actual_row.output_tokens, expected_row.output_tokens)
    end
  end

  describe "conservation" do
    test "every dimension sums to the ledger totals it was sliced from" do
      now = DateTime.utc_now()
      settle_corpus!(now)

      # Mid-hour start, so the read spans whole buckets plus a partial edge
      # hour — the case where a slice can silently double-count or drop rows.
      from = DateTime.add(now, -3 * 3600 - 613, :second)
      expected = raw_totals(from)

      for dimension <- Spend.dimensions() do
        rows = Spend.by_dimension(dimension, from)

        assert sum_int(rows, :requests) == expected.requests,
               "#{dimension} requests do not conserve"

        assert sum_int(rows, :errors) == expected.errors
        assert sum_int(rows, :unpriced) == expected.unpriced
        assert_decimal_equal(sum_decimal(rows, :cost_usd), expected.cost_usd)
        assert_decimal_equal(sum_decimal(rows, :input_tokens), expected.input_tokens)
        assert_decimal_equal(sum_decimal(rows, :output_tokens), expected.output_tokens)
      end
    end

    test "the dimension slices agree with the window summary the dashboard shows" do
      now = DateTime.utc_now()
      settle_corpus!(now)

      from = DateTime.add(now, -3 * 3600 - 613, :second)
      summary = Ledger.summary(from)

      for dimension <- Spend.dimensions() do
        rows = Spend.by_dimension(dimension, from)
        assert sum_int(rows, :requests) == summary.requests
        assert_decimal_equal(sum_decimal(rows, :cost_usd), summary.cost_usd)
      end
    end

    test "an absent dimension value gets its own bucket rather than being dropped" do
      now = DateTime.utc_now()
      settle_corpus!(now)
      from = DateTime.add(now, -3 * 3600 - 613, :second)

      # One request arrived with no key and one with no user; both must be
      # visible as unattributed, which is what keeps the slice conserving.
      unattributed_user = Enum.find(Spend.by_dimension(:user, from), &is_nil(&1.value))
      assert unattributed_user.requests == 2

      unattributed_key = Enum.find(Spend.by_dimension(:key, from), &is_nil(&1.value))
      assert unattributed_key.requests == 1

      # The composite: only the request with neither key nor user is blank;
      # the key-only error row keeps its key.
      unattributed_identity = Enum.find(Spend.by_dimension(:identity, from), &is_nil(&1.value))
      assert unattributed_identity.requests == 1
    end

    test "the identity dimension keys by key and account together" do
      now = DateTime.utc_now()
      %{key_a: key_a, key_b: key_b} = settle_corpus!(now)
      from = DateTime.add(now, -3 * 3600 - 613, :second)

      slices = Spend.by_dimension(:identity, from)

      assert Enum.find(
               slices,
               &(&1.value == Spend.identity_value(key_a.project_id, key_a.id, "user-1", nil, nil))
             ).requests ==
               2

      assert Enum.find(
               slices,
               &(&1.value == Spend.identity_value(key_b.project_id, key_b.id, "user-2", nil, nil))
             ).requests ==
               1

      assert Enum.find(
               slices,
               &(&1.value == Spend.identity_value(key_b.project_id, key_b.id, nil, nil, nil))
             ).requests ==
               1

      # Per-hour buckets carry the same values and sum to the same slices.
      buckets = Spend.buckets(:identity, from)

      assert Enum.sum(Enum.map(buckets, & &1.requests)) ==
               Enum.sum(Enum.map(slices, & &1.requests))

      assert Enum.all?(buckets, &match?(%DateTime{}, &1.bucket_start))
      assert Enum.any?(buckets, &is_nil(&1.value))

      # And the rebuild reproduces it byte-for-byte from raw rows.
      :ok = Spend.rebuild()
      assert Spend.by_dimension(:identity, from) == slices
    end

    test "conservation_findings flags a bucket that stops matching its rows" do
      now = DateTime.utc_now()
      settle_corpus!(now)
      since = DateTime.add(now, -4 * 3600, :second)

      assert Spend.conservation_findings(since) == []

      # Lose one dimension's buckets: the slice now under-reports, and the
      # invariant has to say so. Without this the check could be vacuous.
      Repo.delete_all(from(s in "spend_rollups", where: s.dimension == "user"))

      findings = Spend.conservation_findings(since)
      assert findings != []
      assert Enum.any?(findings, &(&1 =~ "user"))
    end
  end

  describe "reads" do
    test "keys carry their name, and unattributed spend is labelled as such" do
      now = DateTime.utc_now()
      %{key_a: key_a} = settle_corpus!(now)
      from = DateTime.add(now, -3 * 3600 - 613, :second)

      rows = Spend.by_dimension(:key, from)
      row = Enum.find(rows, &(&1.value == key_a.id))

      assert row.label == key_a.name
      assert row.requests == 2

      assert Enum.find(rows, &is_nil(&1.value)).label == "unattributed"
    end

    test "a window whose only rows are unpriced reports nil cost, never zero" do
      now = DateTime.utc_now()

      settle!(
        requested_at: DateTime.add(now, -60, :second),
        requested_model: @free_model,
        resolved_model: @free_model,
        backend_id: "backend-y",
        account_uuid: "user-3",
        usage_override: %{"input_tokens" => 10, "output_tokens" => 1}
      )

      Observe.sync()

      [row] = Spend.by_dimension(:user, DateTime.add(now, -90, :second))

      assert row.value == "user-3"
      assert row.requests == 1
      assert row.unpriced == 1
      assert row.cost_usd == nil
    end

    test "rows are ordered by spend, with unpriced-only slices last" do
      now = DateTime.utc_now()
      settle_corpus!(now)
      from = DateTime.add(now, -3 * 3600 - 613, :second)

      costs = Spend.by_dimension(:backend, from) |> Enum.map(& &1.cost_usd)
      assert List.last(costs) == nil
    end
  end

  describe "burn-down" do
    test "reports recorded spend against a declared budget" do
      {:ok, key, _token} =
        Keys.create_key(%{
          name: "spend-burndown-#{System.unique_integer([:positive])}",
          budget_usd: Decimal.new(100),
          budget_window: "daily"
        })

      settle!(
        requested_at: DateTime.utc_now(),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        backend_id: "backend-x",
        key: key,
        usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0}
      )

      Observe.sync()

      row = Enum.find(Spend.burndown(), &(&1.key_id == key.id))

      # 1M input tokens at $3/M.
      assert_decimal_equal(row.spent_usd, Decimal.new(3))
      assert_decimal_equal(row.budget_usd, Decimal.new(100))
      assert row.window == "daily"
      assert_in_delta row.fraction, 0.03, 0.0001
    end

    test "names the part of a window's spend that is a pricing-policy estimate" do
      {:ok, key, _token} =
        Keys.create_key(%{
          name: "spend-estimate-#{System.unique_integer([:positive])}",
          budget_usd: Decimal.new(100),
          budget_window: "daily"
        })

      settle!(
        requested_at: DateTime.utc_now(),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        backend_id: "backend-x",
        key: key,
        usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0}
      )

      Observe.sync()
      assert Enum.find(Spend.burndown(), &(&1.key_id == key.id)).estimated_usd == nil

      # As if the subscription pricing policy had estimated it (ADR-0300).
      Repo.update_all(
        from(r in "gateway_requests",
          where: r.virtual_key_id == type(^key.id, :binary_id)
        ),
        set: [cost_basis: "estimated_api_equivalent"]
      )

      row = Enum.find(Spend.burndown(), &(&1.key_id == key.id))
      assert_decimal_equal(row.spent_usd, Decimal.new(3))
      assert_decimal_equal(row.estimated_usd, Decimal.new(3))
    end

    test "rows name the key's person, and are ordered fullest budget first" do
      suffix = System.unique_integer([:positive])

      {:ok, low, _} =
        Keys.create_key(%{
          name: "bd-low-#{suffix}",
          budget_usd: Decimal.new(100),
          budget_window: "daily"
        })

      {:ok, high, _} =
        Keys.create_key(%{
          name: "bd-high-#{suffix}",
          budget_usd: Decimal.new(100),
          budget_window: "daily"
        })

      {:ok, person} = Ixway.Org.create_principal(%{kind: "human", display_name: "Ada Owner"})

      # The key's seeded principal gives way to a person's claim, as in Settings.
      Repo.delete_all(
        from i in Ixway.Org.PrincipalIdentity,
          where: i.kind == "virtual_key" and i.value == ^high.id
      )

      {:ok, _} =
        Ixway.Org.claim_identity(%{
          principal_id: person.id,
          kind: "virtual_key",
          value: high.id
        })

      settle!(
        requested_at: DateTime.utc_now(),
        requested_model: @priced_model,
        resolved_model: @priced_model,
        backend_id: "backend-x",
        key: high,
        usage_override: %{"input_tokens" => 1_000_000, "output_tokens" => 0}
      )

      Observe.sync()

      rows = Spend.burndown()
      ids = Enum.map(rows, & &1.key_id)
      assert Enum.find_index(ids, &(&1 == high.id)) < Enum.find_index(ids, &(&1 == low.id))

      assert Enum.find(rows, &(&1.key_id == high.id)).owner ==
               %{id: person.id, name: "Ada Owner"}
    end

    test "a key the roster does not resolve has no owner" do
      {:ok, key, _} =
        Keys.create_key(%{
          name: "bd-ownerless-#{System.unique_integer([:positive])}",
          budget_usd: Decimal.new(10),
          budget_window: "daily"
        })

      row =
        DateTime.utc_now()
        |> Spend.burndown(%Ixway.Org.Mapping{})
        |> Enum.find(&(&1.key_id == key.id))

      assert row.owner == nil
    end

    test "keys without a declared budget are absent, not shown at zero" do
      key = new_key!("spend-unbudgeted")
      refute Enum.any?(Spend.burndown(), &(&1.key_id == key.id))
    end
  end

  describe "policy refusals" do
    # A rate refusal on one key, a budget refusal on another, and a backend
    # failure with no key, in one interior hour and in the current one.
    defp settle_refusals!(at, key_a, key_b) do
      settle!(
        requested_at: at,
        requested_model: @free_model,
        key: key_a,
        status: :gateway_error,
        http_status: 429,
        error: Refusal.rate_error(key_a, :tpm, "tpm used")
      )

      settle!(
        requested_at: at,
        requested_model: @free_model,
        key: key_b,
        status: :gateway_error,
        http_status: 429,
        error: %{"type" => "permission_error", "dimension" => "budget", "cause" => "reached"}
      )

      settle!(
        requested_at: at,
        requested_model: @free_model,
        resolved_model: @free_model,
        backend_id: "backend-x",
        status: :upstream_error,
        http_status: 502
      )
    end

    test "every dimension counts them apart from errors, and a rebuild agrees" do
      now = DateTime.utc_now()
      key_a = new_key!("spend-refused-a")
      key_b = new_key!("spend-refused-b")
      settle_refusals!(DateTime.add(now, -2 * 3600, :second), key_a, key_b)
      settle_refusals!(now, key_a, key_b)
      Observe.sync()

      from = DateTime.add(now, -3 * 3600, :second)

      for dimension <- Spend.dimensions() do
        slices = Spend.by_dimension(dimension, from)
        assert sum_int(slices, :errors) == 6, "#{dimension} errors"
        assert sum_int(slices, :refused) == 4, "#{dimension} refused"
      end

      by_key = Map.new(Spend.by_dimension(:key, from), &{&1.value, &1})
      assert %{errors: 2, refused: 2} = by_key[key_a.id]
      assert %{errors: 2, refused: 2} = by_key[key_b.id]
      assert %{errors: 2, refused: 0} = by_key[nil]

      expected = Spend.by_dimension(:identity, from)
      Repo.delete_all(from(s in "spend_rollups"))
      :ok = Spend.rebuild()
      assert Spend.by_dimension(:identity, from) == expected
    end

    test "conservation_findings reports buckets that predate the refusal count" do
      now = DateTime.utc_now()
      since = DateTime.add(now, -3 * 3600, :second)
      settle_refusals!(DateTime.add(now, -2 * 3600, :second), new_key!("a"), new_key!("b"))
      Observe.sync()

      assert Spend.conservation_findings(since) == []

      Repo.update_all(from(s in "spend_rollups"), set: [refused: 0])
      findings = Spend.conservation_findings(since)

      assert length(findings) == length(Spend.dimensions())
      assert Enum.all?(findings, &(&1 =~ "0 policy refusal(s), but the ledger holds 2"))
    end
  end

  describe "rebuild" do
    test "re-derives every dimension's buckets from raw rows" do
      now = DateTime.utc_now()
      settle_corpus!(now)
      from = DateTime.add(now, -3 * 3600 - 613, :second)

      expected =
        Map.new(Spend.dimensions(), fn dimension ->
          {dimension, Spend.by_dimension(dimension, from)}
        end)

      Repo.delete_all(from(s in "spend_rollups"))

      refute Enum.map(Spend.by_dimension(:key, from), & &1.value) ==
               Enum.map(expected[:key], & &1.value)

      :ok = Spend.rebuild()

      for dimension <- Spend.dimensions() do
        assert_rows_equal(Spend.by_dimension(dimension, from), expected[dimension])
      end
    end
  end
end
