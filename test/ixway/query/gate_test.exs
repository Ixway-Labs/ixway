defmodule Ixway.Query.GateTest do
  @moduledoc """
  ADR-0066 applied by the query surface, on the seeded roster: every gate
  state against a `principal` grain, an `org_unit` grain, a `principal`
  filter and the `principals` lookup — refused with a path when the level
  is off, suppressed with a count under a floor, folded into the parent
  unit with the fold stated, prose withheld beside a name — and the two
  rewrites the org model needs: `org_unit` selects a subtree, and
  `unattributed` names the rows that resolve to nobody.

  Suppression hides a row, never the money: every folded figure is
  asserted to land in the parent's row.
  """

  use Ixway.QueryCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Query.Presenter

  setup do
    now = DateTime.utc_now()
    ids = seed_corpus(now)

    # The exit runs outside the test's checkout; the store is on the primary,
    # and so is its audit trail — every put and reset here really commits a
    # transition, which the settings suites count, so those go too.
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

  @by_person %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["principal"],
    "aggregate" => [%{"count" => true}, %{"sum" => "cost_usd"}],
    "order_by" => [%{"count" => "desc"}]
  }

  @by_unit %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["org_unit"],
    "aggregate" => [%{"count" => true}, %{"sum" => "cost_usd"}],
    "order_by" => [%{"count" => "desc"}]
  }

  describe "the default gate (level on, floor 1)" do
    test "names people and units, resolved from the ledger's identities", %{
      principals: %{ada: ada, bob: bob},
      units: %{beta_eng: beta_eng, platform: platform}
    } do
      assert {:ok, people} = Query.run(@by_person, Scope.universal())

      # The planner's unpriced count rides beside the sum: ada's four
      # include one the price table could not match.
      assert people.rows == [
               %{
                 "principal" => ada,
                 "count" => 4,
                 "sum_cost_usd" => "4.50",
                 "unpriced_cost_usd" => 1
               },
               %{
                 "principal" => bob,
                 "count" => 1,
                 "sum_cost_usd" => "10.00",
                 "unpriced_cost_usd" => 0
               }
             ]

      refute Enum.any?(people.notes, &(&1 =~ "floor" or &1 =~ "individual level"))

      assert {:ok, units} = Query.run(@by_unit, Scope.universal())

      assert units.rows == [
               %{
                 "org_unit" => platform,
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
    end

    test "a unit filter selects its subtree; unattributed names the rows that resolve to nobody",
         %{units: %{eng: eng, beta_eng: beta_eng, platform: platform}} do
      count = fn where ->
        {:ok, %{rows: [%{"count" => n}]}} =
          Query.run(
            %{
              "from" => "requests",
              "time_range" => %{"last" => "7d"},
              "where" => where,
              "aggregate" => [%{"count" => true}]
            },
            Scope.universal()
          )

        n
      end

      # The projects deliberately reuse a materialized path. A subtree
      # expansion must follow its selected unit's project as well as its path.
      assert count.(%{"org_unit" => eng}) == 4
      assert count.(%{"org_unit" => beta_eng}) == 1
      assert count.(%{"org_unit" => platform}) == 4
      assert count.(%{"org_unit" => %{"neq" => platform}}) == 1
      assert count.(%{"principal" => Org.unattributed_value()}) == 0
      assert count.(%{"principal" => %{"neq" => Org.unattributed_value()}}) == 5
      assert count.(%{"principal" => %{"exists" => false}}) == 0
    end

    test "prose is withheld beside a name unless narratives are on", %{
      principals: %{ada: ada}
    } do
      spec = %{
        "from" => "sessions",
        "time_range" => %{"last" => "7d"},
        "where" => %{"principal" => ada}
      }

      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert [%{"principal" => ^ada}] = result.rows
      refute Enum.any?(result.columns, &(&1.type == :prose))
      assert Enum.any?(result.notes, &(&1 =~ "individual_narratives"))
      # The same reason the dashboard gives: a setting, not the caller's role.
      assert Enum.any?(result.notes, &(&1 =~ "not a permission of a role"))

      # Without a person named, a session row keeps its prose.
      assert {:ok, unnamed} = Query.run(Map.delete(spec, "where"), Scope.universal())
      assert Enum.any?(unnamed.columns, &(&1.name == "purpose"))

      {:ok, _} = Settings.put("insights.individual_narratives", true, nil, "test")
      assert {:ok, result} = Query.run(spec, Scope.universal())
      assert Enum.any?(result.columns, &(&1.name == "purpose"))
      refute Enum.any?(result.notes, &(&1 =~ "individual_narratives"))
    end
  end

  describe "individual level off" do
    setup do
      {:ok, _} = Settings.put("insights.individual_level", false, nil, "test")
      :ok
    end

    test "principal is refused as a group key, a filter, a joined field and an entity, with a path",
         %{principals: %{ada: ada}} do
      assert {:error, {:invalid, [%{path: "group_by", message: message}]}} =
               Query.run(@by_person, Scope.universal())

      assert message =~ "individual level is off"

      assert {:error, {:invalid, [%{path: "where"}]}} =
               Query.run(
                 %{
                   "from" => "requests",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"principal" => ada}
                 },
                 Scope.universal()
               )

      assert {:error, {:invalid, [%{path: "where"}]}} =
               Query.run(
                 %{
                   "from" => "turns",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"session.principal" => ada}
                 },
                 Scope.universal()
               )

      assert {:error, {:invalid, [%{path: "from"}]}} =
               Query.run(%{"from" => "principals"}, Scope.universal())

      # Units still answer: the tree is not a person.
      assert {:ok, %{rows: [_, _]}} = Query.run(@by_unit, Scope.universal())
    end

    test "an ungrouped row carries no principal column, and describe/0 says so" do
      assert {:ok, result} =
               Query.run(
                 %{"from" => "requests", "time_range" => %{"last" => "7d"}},
                 Scope.universal()
               )

      refute Enum.any?(result.columns, &(&1.name == "principal"))
      assert Enum.any?(result.columns, &(&1.name == "org_unit"))

      requests = Enum.find(Query.describe().entities, &(&1.name == :requests))
      refute Enum.any?(requests.dimensions, &(&1.name == :principal))
      refute Enum.any?(Query.describe().entities, &(&1.name == :principals))
    end
  end

  describe "under a floor" do
    setup %{units: %{eng: eng}, now: now} = ctx do
      # Cy and Dax belong directly to Alpha's parent unit, so it reaches
      # two members without borrowing Bob from Beta's matching path.
      Ixway.Repo.insert_all("principals", [
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          project_id: Ecto.UUID.dump!(alpha_project()),
          kind: "human",
          display_name: "ixq-Cy",
          status: "active",
          inserted_at: DateTime.to_naive(now),
          updated_at: DateTime.to_naive(now)
        }
      ])

      [cy] =
        Ixway.Repo.query!("SELECT id FROM principals WHERE display_name = 'ixq-Cy'").rows
        |> List.flatten()

      Ixway.Repo.insert_all("memberships", [
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          principal_id: cy,
          project_id: Ecto.UUID.dump!(alpha_project()),
          org_unit_id: Ecto.UUID.dump!(eng),
          valid_from: DateTime.add(now, -10, :day),
          primary: true,
          inserted_at: DateTime.to_naive(now),
          updated_at: DateTime.to_naive(now)
        }
      ])

      {:ok, dax} =
        Org.create_principal(%{
          project_id: alpha_project(),
          kind: "human",
          display_name: "ixq-Dax"
        })

      {:ok, _} =
        Org.create_membership(%{
          principal_id: dax.id,
          org_unit_id: eng,
          valid_from: DateTime.add(now, -10, :day)
        })

      Ixway.Repo.insert_all("principal_identities", [
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          principal_id: cy,
          project_id: Ecto.UUID.dump!(alpha_project()),
          kind: "virtual_key",
          value: ctx.alpha_key,
          source: "manual",
          valid_from: DateTime.add(now, -10, :day),
          inserted_at: DateTime.to_naive(now),
          updated_at: DateTime.to_naive(now)
        }
      ])

      # An Alpha request directly in the parent makes the fold observable.
      # The existing account claim keeps Ada's four requests in Platform.
      original = Ixway.Repo.get!(Ixway.Observe.RequestRecord, ctx.requests.r5)

      Ixway.Repo.insert!(%{
        original
        | id: Ecto.UUID.generate(),
          virtual_key_id: ctx.alpha_key,
          project_id: alpha_project(),
          derived_session_id: ctx.alpha_session,
          account_uuid: nil,
          chain_seq: System.unique_integer([:positive]),
          idempotency_key: :crypto.strong_rand_bytes(16),
          row_hash: :crypto.strong_rand_bytes(32)
      })

      {:ok, _} = Settings.put("insights.min_group_size", 2, nil, "test")
      :ok
    end

    test "person rows are suppressed with a count, never silently", %{principals: %{ada: ada}} do
      assert {:ok, result} = Query.run(@by_person, Scope.universal())
      assert result.rows == []

      assert Enum.any?(
               result.notes,
               &(&1 == "3 people below the floor of 2 — shown in the total above, not as rows")
             )

      # A filter naming one person is a person row by another route.
      assert {:error, {:invalid, [%{path: "where", message: message}]}} =
               Query.run(
                 %{
                   "from" => "requests",
                   "time_range" => %{"last" => "7d"},
                   "where" => %{"principal" => ada}
                 },
                 Scope.universal()
               )

      assert message =~ "floor of 2"

      assert {:error, {:invalid, [%{path: "from"}]}} =
               Query.run(%{"from" => "principals"}, Scope.universal())
    end

    test "a unit under the floor folds into its parent, money included", %{
      units: %{eng: eng}
    } do
      assert {:ok, result} = Query.run(@by_unit, Scope.universal())

      # platform (one member) folds into eng (two): eng's row carries both.
      # The unpriced count folds with the money: it is additive too.
      assert result.rows == [
               %{
                 "org_unit" => eng,
                 "count" => 5,
                 "sum_cost_usd" => "14.50",
                 "unpriced_cost_usd" => 1
               }
             ]

      assert Enum.any?(
               result.notes,
               &(&1 ==
                   "2 units with 2 members below the floor of 2 — shown in the total above, not as rows")
             )

      # With another key beside the unit the fold keeps the other key.
      by_unit_and_model = Map.put(@by_unit, "group_by", ["org_unit", "model"])
      assert {:ok, result} = Query.run(by_unit_and_model, Scope.universal())

      assert Enum.sort_by(result.rows, & &1["model"]) == [
               %{
                 "org_unit" => eng,
                 "model" => "haiku",
                 "count" => 2,
                 "sum_cost_usd" => "0.50",
                 "unpriced_cost_usd" => 1
               },
               %{
                 "org_unit" => eng,
                 "model" => "opus",
                 "count" => 3,
                 "sum_cost_usd" => "14.00",
                 "unpriced_cost_usd" => 0
               }
             ]

      # A non-additive measure cannot fold; the rows go and the note says so.
      p95 = @by_unit |> Map.put("aggregate", [%{"p95" => "ttft_ms"}]) |> Map.delete("order_by")
      assert {:ok, result} = Query.run(p95, Scope.universal())
      assert [%{"org_unit" => ^eng}] = result.rows
      assert Enum.any?(result.notes, &(&1 =~ "below the floor"))
    end

    test "a unit under the floor with no parent in the result is withheld, not shown", %{
      units: %{platform: platform}
    } do
      only_platform = Map.put(@by_unit, "where", %{"org_unit" => platform})
      assert {:ok, result} = Query.run(only_platform, Scope.universal())
      assert result.rows == []
      assert Enum.any?(result.notes, &(&1 =~ "1 unit with 1 member below the floor of 2"))
    end

    test "the wire form carries the notes" do
      assert {:ok, result} = Query.run(@by_person, Scope.universal())
      assert %{notes: [_ | _]} = Presenter.to_map(result)
    end
  end
end
