defmodule Ixway.Admin.Operations.RoutingProfilePutTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.RoutingProfilePut
  alias Ixway.Operator.{Connections, RoutingChanges}

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    operator = user_fixture(%{role: "operator"})

    %{
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id})
    }
  end

  defp params(args) do
    {:ok, params} = RoutingProfilePut.cast(args)
    params
  end

  defp saved(name), do: RoutingChanges.saved_profile(Connections.stored_document(), name)

  test "kind, tier and a closed input schema" do
    assert RoutingProfilePut.kind() == "routing.profile.put"
    assert RoutingProfilePut.tier() == 2
    assert %{"additionalProperties" => false} = RoutingProfilePut.input_schema()
    assert "system_one" in RoutingProfilePut.input_schema()["properties"]["strategy"]["enum"]
  end

  describe "cast/1" do
    test "bounds task intent's tasks and each task's targets before reading them" do
      task = fn targets -> %{"name" => "ui", "definition" => "UI.", "targets" => targets} end
      lane = fn n -> for i <- 1..n, do: "w7-local/m#{i}" end
      args = &%{"name" => "ixway/w7", "targets" => ["w7-local/fast"], "strategy_options" => &1}

      assert {:ok, params} = RoutingProfilePut.cast(args.(%{"tasks" => [task.(lane.(32))]}))

      assert [%{"targets" => [%{"backend" => "w7-local", "model" => "m1"} | _]}] =
               params["strategy_options"]["tasks"]

      assert {:error, _} = RoutingProfilePut.cast(args.(%{"tasks" => [task.(lane.(33))]}))

      assert {:error, _} =
               RoutingProfilePut.cast(
                 args.(%{"tasks" => List.duplicate(task.(["w7-local/a"]), 17)})
               )
    end

    test "normalises targets, strategy and fallbacks" do
      assert {:ok, params} =
               RoutingProfilePut.cast(%{
                 "name" => " ixway/w7 ",
                 "targets" => ["w7-local/fast", %{"backend" => "w7-local", "model" => "a/b"}],
                 "strategy" => "Ixway.Gateway.Routing.Stage",
                 "fallbacks" => %{"capacity" => "w7-local/fast", "safety" => nil},
                 "max_cost_per_mtok" => 2.5
               })

      assert params["name"] == "ixway/w7"

      assert params["targets"] == [
               %{"backend" => "w7-local", "model" => "fast"},
               %{"backend" => "w7-local", "model" => "a/b"}
             ]

      assert params["strategy"] == "stage"

      assert params["fallbacks"] == %{
               "capacity" => %{"backend" => "w7-local", "model" => "fast"},
               "safety" => nil
             }

      assert params["max_cost_per_mtok"] == "2.5"
    end

    test "refuses unknown keys and malformed values" do
      assert {:error, "Unknown field: client."} =
               RoutingProfilePut.cast(%{"name" => "ixway/w7", "client" => "X"})

      assert {:error, _} = RoutingProfilePut.cast(%{"targets" => ["w7-local/fast"]})
      assert {:error, _} = RoutingProfilePut.cast(%{"name" => "ixway/w7", "targets" => ["fast"]})
      assert {:error, _} = RoutingProfilePut.cast(%{"name" => "ixway/w7", "targets" => []})
      assert {:error, _} = RoutingProfilePut.cast(%{"name" => "ixway/w7", "strategy" => "magic"})
      assert {:error, _} = RoutingProfilePut.cast(%{"name" => "ixway/w7", "mode" => "loud"})
      assert {:error, _} = RoutingProfilePut.cast(%{"name" => "ixway/w7", "pin" => "yes"})

      assert {:error, _} =
               RoutingProfilePut.cast(%{"name" => "ixway/w7", "fallbacks" => %{"other" => nil}})
    end
  end

  test "permitted? follows the gateway configuration role", %{token_scope: token_scope} do
    params = params(%{"name" => "ixway/w7"})
    assert RoutingProfilePut.permitted?(token_scope, params)
    finance = user_fixture(%{role: "finance"})
    refute RoutingProfilePut.permitted?(Access.scope(%{id: finance.id}), params)
  end

  describe "describe/2" do
    test "a new profile: readable after, counts, and an absent fence", %{token_scope: token_scope} do
      assert {:ok, description} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{"name" => "ixway/w7", "targets" => ["w7-local/slow", "w7-local/fast"]})
               )

      assert description.label == "Create routing profile"
      assert description.before == "—"
      assert description.after =~ "models: 1. w7-local / slow, 2. w7-local / fast"
      assert description.fence == %{"profile" => "ixway/w7", "revision" => "absent"}
      text = Enum.join(description.consequences, " ")
      assert text =~ "go to w7-local / slow first"
      assert text =~ "Active keys that get ixway/w7 as their default"
      assert text =~ "Active keys that may name ixway/w7 as their model"
    end

    test "an existing profile keeps omitted fields and fences on its revision", %{
      token_scope: token_scope
    } do
      revision = RoutingChanges.profile_fence(Connections.stored_document(), "ixway/w7-base")

      assert {:ok, description} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{"name" => "ixway/w7-base", "mode" => "enforce", "pin" => false})
               )

      assert description.label == "Change routing profile"
      assert description.before =~ "Shadow · pin on"
      assert description.after =~ "Enforced · pin off"
      assert description.after =~ "models: 1. w7-local / fast"
      assert description.fence == %{"profile" => "ixway/w7-base", "revision" => revision}
    end

    test "refuses what the editor refuses, in sentences", %{token_scope: token_scope} do
      assert {:error, message} =
               RoutingProfilePut.describe(token_scope, params(%{"name" => "ixway/w7"}))

      assert message =~ "list its targets"

      assert {:error, message} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{"name" => "ixway/w7", "targets" => ["w7-local/missing"]})
               )

      assert message =~ "its provider does not serve it"

      assert {:error, message} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{
                   "name" => "ixway/w7",
                   "targets" => ["w7-local/fast"],
                   "minimum_quality" => "frontier"
                 })
               )

      assert message =~ "Frontier minimum"

      assert {:error, message} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{
                   "name" => "ixway/w7",
                   "targets" => ["w7-local/fast"],
                   "strategy_options" => %{"client" => "Elixir.System"}
                 })
               )

      assert message =~ "has no option client"

      assert {:error, message} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{
                   "name" => "ixway/w7",
                   "targets" => ["w7-local/fast"],
                   "fallbacks" => %{"safety" => "w7-local/slow"}
                 })
               )

      assert is_binary(message)

      assert {:error, "The profile already reads that way."} =
               RoutingProfilePut.describe(
                 token_scope,
                 params(%{"name" => "ixway/w7-base", "mode" => "shadow"})
               )
    end

    test "a strategy change starts from its defaults; options are the form's", %{
      token_scope: token_scope,
      scope: scope
    } do
      args = %{
        "name" => "ixway/w7",
        "targets" => ["w7-local/fast", "w7-local/slow"],
        "strategy" => "pool",
        "strategy_options" => %{"objective" => "remaining_quality"}
      }

      assert {:error, _invalid_value} = RoutingProfilePut.describe(token_scope, params(args))

      args = put_in(args, ["strategy_options", "objective"], "remaining_quota")
      {:ok, %{fence: fence}} = RoutingProfilePut.describe(token_scope, params(args))
      assert {:ok, _} = RoutingProfilePut.apply(scope, params(args), fence)

      assert %{
               "module" => "Ixway.Gateway.Routing.Pool",
               "opts" => %{"objective" => "remaining_quota"}
             } =
               saved("ixway/w7")["strategy"]
    end
  end

  describe "apply/3" do
    test "creates the profile as the assured approver", %{scope: scope, token_scope: token_scope} do
      params =
        params(%{
          "name" => "ixway/w7",
          "targets" => ["w7-local/fast", "w7-local/slow"],
          "fallbacks" => %{"capacity" => "w7-local/slow"}
        })

      {:ok, %{fence: fence}} = RoutingProfilePut.describe(token_scope, params)
      assert {:error, :forbidden} = RoutingProfilePut.apply(token_scope, params, fence)
      assert {:ok, %{summary: summary}} = RoutingProfilePut.apply(scope, params, fence)
      assert summary =~ "Saved routing profile ixway/w7"

      assert %{"fallbacks" => %{"capacity" => %{"model" => "slow"}}, "pin" => true} =
               saved("ixway/w7")

      # The name is no longer absent: a second apply of the same plan is stale.
      assert {:error, :stale_revision} = RoutingProfilePut.apply(scope, params, fence)
    end

    test "is refused when the profile changed after planning", %{
      scope: scope,
      token_scope: token_scope
    } do
      params = params(%{"name" => "ixway/w7-base", "targets" => ["w7-local/slow"]})
      {:ok, %{fence: fence}} = RoutingProfilePut.describe(token_scope, params)

      revision = RoutingChanges.profile_fence(Connections.stored_document(), "ixway/w7-base")

      {:ok, _} =
        RoutingChanges.put_profile(
          scope,
          "ixway/w7-base",
          profile("ixway/w7-base", ["fast", "slow"]),
          revision
        )

      assert {:error, :stale_revision} = RoutingProfilePut.apply(scope, params, fence)
    end
  end
end
