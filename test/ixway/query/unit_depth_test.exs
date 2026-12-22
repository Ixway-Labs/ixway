defmodule Ixway.Query.UnitDepthTest do
  @moduledoc """
  `group_by: org_unit` with `unit_depth`: the units the views resolve (a
  person's leaf unit) folded into their ancestors at the depth asked for,
  after the SQL. The fold conserves — units plus *Unattributed* equal the
  total, in every measure — and ADR-0066's floor is applied to the folded
  rows, not the leaves.
  """

  use Ixway.QueryCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Operator.Settings
  alias Ixway.Org

  setup do
    now = DateTime.utc_now()
    ids = seed_corpus(now)

    on_exit(fn ->
      :ok = Sandbox.checkout(Ixway.Repo, sandbox: false)
      for key <- Org.insights_keys(), do: {:ok, _} = Settings.reset(key, nil, "test")

      Ixway.Repo.query!(
        "DELETE FROM operator_setting_changes WHERE setting_key LIKE 'insights.%' AND source = 'test'"
      )

      Sandbox.checkin(Ixway.Repo)
    end)

    {:ok, Map.put(ids, :now, now)}
  end

  @by_unit %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["org_unit"],
    "aggregate" => [%{"count" => true}, %{"sum" => "cost_usd"}],
    "order_by" => [%{"count" => "desc"}]
  }

  defp run!(spec) do
    assert {:ok, result} = Query.run(spec, Scope.universal())
    result
  end

  defp total(result, column),
    do:
      result.rows
      |> Enum.map(&(&1[column] || 0))
      |> Enum.map(&if(is_binary(&1), do: Decimal.new(&1), else: &1))
      |> Enum.reduce(0, fn
        n, %Decimal{} = acc -> Decimal.add(acc, n)
        n, acc when is_integer(acc) and is_integer(n) -> acc + n
        n, acc -> Decimal.add(Decimal.new(acc), n)
      end)

  test "a leaf unit folds into its ancestor at the depth, money and unpriced count included",
       %{units: %{eng: eng, platform: platform, beta_eng: beta_eng}} do
    leaves = run!(@by_unit)
    assert Enum.map(leaves.rows, & &1["org_unit"]) == [platform, beta_eng]

    folded = run!(Map.put(@by_unit, "unit_depth", 1))

    # Ada's four requests sat in platform (depth 2); at depth 1 they are eng's.
    assert folded.rows == [
             %{
               "org_unit" => eng,
               "count" => 4,
               "sum_cost_usd" => "4.50",
               "unpriced_cost_usd" => 1
             },
             %{
               "org_unit" => beta_eng,
               "count" => 1,
               "sum_cost_usd" => "10.00",
               "unpriced_cost_usd" => 0
             }
           ]

    assert "units folded to depth 1" in folded.notes
    # Depth 2 leaves both leaves where they are: nothing to say, nothing changed.
    deep = run!(Map.put(@by_unit, "unit_depth", 2))
    assert deep.rows == leaves.rows
    refute Enum.any?(deep.notes, &(&1 =~ "folded to depth"))
  end

  # A copy of the beta request ($10.00) under the alpha key, with the given account.
  defp clone_request(ctx, account) do
    original = Ixway.Repo.get!(Ixway.Observe.RequestRecord, ctx.requests.r5)

    Ixway.Repo.insert!(%{
      original
      | id: Ecto.UUID.generate(),
        virtual_key_id: ctx.alpha_key,
        project_id: alpha_project(),
        derived_session_id: ctx.alpha_session,
        account_uuid: account,
        chain_seq: System.unique_integer([:positive]),
        idempotency_key: :crypto.strong_rand_bytes(16),
        row_hash: :crypto.strong_rand_bytes(32)
    })
  end

  test "sibling units merge, the fold conserves, and Unattributed stays its own row", ctx do
    %{eng: eng, beta_eng: beta_eng} = ctx.units

    # Eve is in a second unit beneath eng, so two leaves share one ancestor.
    {:ok, infra} =
      Org.create_unit(%{project_id: alpha_project(), name: "ixq-infra", parent_id: eng})

    {:ok, eve} =
      Org.create_principal(%{project_id: alpha_project(), kind: "human", display_name: "ixq-Eve"})

    {:ok, _} =
      Org.create_membership(%{
        principal_id: eve.id,
        org_unit_id: infra.id,
        valid_from: DateTime.add(ctx.now, -10, :day)
      })

    {:ok, _} =
      Org.claim_identity(%{
        principal_id: eve.id,
        kind: "account_uuid",
        value: "u_eve",
        valid_from: DateTime.add(ctx.now, -10, :day)
      })

    clone_request(ctx, "u_eve")
    # No account and a key nobody claims: resolves to no one.
    clone_request(ctx, nil)

    leaves = run!(@by_unit)
    folded = run!(Map.put(@by_unit, "unit_depth", 1))

    assert leaves.rows |> Enum.map(& &1["org_unit"]) |> MapSet.new() ==
             MapSet.new([ctx.units.platform, beta_eng, infra.id, nil])

    # platform and infra merged into eng; the rest are untouched.
    assert folded.rows |> Enum.map(& &1["org_unit"]) |> MapSet.new() ==
             MapSet.new([eng, beta_eng, nil])

    assert %{"count" => 5, "sum_cost_usd" => "14.50", "unpriced_cost_usd" => 1} =
             Enum.find(folded.rows, &(&1["org_unit"] == eng))

    unattributed = Enum.find(folded.rows, &is_nil(&1["org_unit"]))
    assert %{"count" => 1, "sum_cost_usd" => "10.00"} = unattributed

    # Units plus Unattributed equal the total, in every measure — before and after.
    for column <- ["count", "sum_cost_usd", "unpriced_cost_usd"],
        do:
          assert(
            Decimal.eq?(Decimal.new(total(folded, column)), Decimal.new(total(leaves, column)))
          )

    assert total(folded, "count") == 7
    # The planner's order is kept: biggest first.
    assert hd(folded.rows)["org_unit"] == eng
  end

  test "a unit under the floor is judged as the folded unit, not the leaves", %{
    units: %{eng: eng},
    now: now
  } do
    # eng itself has two direct members; platform, beneath it, has one (Ada).
    for name <- ~w(ixq-Cy ixq-Dax) do
      {:ok, person} =
        Org.create_principal(%{project_id: alpha_project(), kind: "human", display_name: name})

      {:ok, _} =
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: eng,
          valid_from: DateTime.add(now, -10, :day)
        })
    end

    {:ok, _} = Settings.put("insights.min_group_size", 2, nil, "test")

    # By leaf, platform has one member: under the floor, and its parent is not in the result.
    refute Enum.any?(run!(@by_unit).rows, &(&1["org_unit"] == eng))

    # Folded to depth 1, Ada's four requests are eng's, and eng clears the floor.
    folded = run!(Map.put(@by_unit, "unit_depth", 1))

    assert %{"count" => 4, "sum_cost_usd" => "4.50"} =
             Enum.find(folded.rows, &(&1["org_unit"] == eng))
  end

  test "principal grouping resolves identities in SQL and agrees with the roster", %{
    principals: %{ada: ada, bob: bob}
  } do
    result =
      run!(%{@by_unit | "group_by" => ["principal"]})

    assert Enum.sort(Enum.map(result.rows, & &1["principal"])) == Enum.sort([ada, bob])
  end

  test "a unit depth on a spec that does not group by unit is a parse problem" do
    assert {:error, {:invalid, [%{path: "unit_depth"}]}} =
             Query.run(
               Map.put(@by_unit, "group_by", ["model"]) |> Map.put("unit_depth", 1),
               Scope.universal()
             )
  end
end
