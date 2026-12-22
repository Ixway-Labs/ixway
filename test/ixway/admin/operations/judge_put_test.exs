defmodule Ixway.Admin.Operations.JudgePutTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{JudgePut, RoutingProfilePut}
  alias Ixway.Operator.{SettingChange, Settings, SettingsCache, SystemOneProfiles}
  alias Ixway.Routing.Intelligence.Config

  @judge %{
    "name" => "w8-judge",
    "provider" => "endpoint",
    "model" => "w8-model-1",
    "base_url" => "http://judge.w8.example",
    "residency" => "local",
    "credential" => nil,
    "enabled" => false
  }

  setup do
    old = :ets.lookup(SettingsCache.table(), Config.setting())
    restore = install_topology!()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
      restore_topology(restore)
    end)

    operator = user_fixture(%{role: "operator"})
    %{scope: Scope.for_user(operator), token_scope: Access.scope(%{id: operator.id})}
  end

  defp params(args) do
    {:ok, params} = JudgePut.cast(args)
    params
  end

  defp create!(scope, token_scope, args \\ @judge) do
    {:ok, %{fence: fence}} = JudgePut.describe(token_scope, params(args))
    applied!(JudgePut.apply(scope, params(args), fence))
  end

  # A plan applies inside a checked command, which publishes the setting
  # when it commits; called directly, the test publishes it.
  defp applied!(result) do
    assert {:ok, _} = result
    Settings.refresh_current(Config.setting(), true)
    result
  end

  test "kind, tier and a closed schema" do
    assert JudgePut.kind() == "judge.put"
    assert JudgePut.tier() == 2
    assert %{"additionalProperties" => false, "required" => ["name"]} = JudgePut.input_schema()
  end

  test "cast refuses unknown fields, key values and malformed cards" do
    assert {:error, "Unknown field: credential_value."} =
             JudgePut.cast(%{"name" => "j", "credential_value" => "sk-abc"})

    assert {:error, message} = JudgePut.cast(%{"name" => "j", "credential" => "sk-abc"})
    assert message =~ "Never a key value"
    assert {:error, _} = JudgePut.cast(%{"name" => "has space"})
    assert {:error, _} = JudgePut.cast(%{"name" => "j", "cards" => [%{"backend" => "b"}]})
    assert {:error, _} = JudgePut.cast(%{"name" => "j", "provider" => "magic"})
    assert {:error, _} = JudgePut.cast(%{"name" => "j", "threshold" => "high"})
  end

  test "typed controls reject ambiguous input without coercing strings or secrets" do
    for {field, value, reason} <- [
          {"enabled", "yes", "true or false"},
          {"model", 1, "as text"},
          {"timeout_ms", 2.5, "whole number"},
          {"rates", %{"input" => 1.0}, "USD per million"},
          {"cards", List.duplicate(%{}, 33), "at most 32"},
          {"import_cards_from", "", "routing profile"},
          {"api_key_ids", "all", "list"},
          {"api_key_ids", ["missing"], "UUID"},
          {"credential", %{"raw" => "untrusted"}, "Never a key value"}
        ] do
      assert {:error, message} = JudgePut.cast(Map.put(@judge, field, value))
      assert message =~ reason
      refute message =~ "untrusted"
    end

    assert {:error, _} = JudgePut.cast([])
    assert {:error, _} = JudgePut.cast(%{})
    id = Ecto.UUID.generate()

    assert {:ok, %{"api_key_ids" => [^id], "timeout_ms" => 5000, "resource_key" => nil}} =
             JudgePut.cast(%{
               "name" => "judge",
               "api_key_ids" => [id, id],
               "timeout_ms" => 5000,
               "resource_key" => nil
             })
  end

  test "review discloses paid background use, the byte limit and the destination before enabling",
       %{
         scope: scope,
         token_scope: token_scope
       } do
    args =
      Map.merge(@judge, %{
        "enabled" => true,
        "credential" => %{"env" => "IXWAY_FIXTURE_JUDGE"},
        "max_request_bytes" => 4096,
        "rates" => %{"input" => "1.5", "output" => "4", "source" => "operator"}
      })

    assert {:ok, plan} = JudgePut.describe(token_scope, params(args))
    summary = Enum.join(plan.consequences, " ")
    assert summary =~ "paid background evaluations"
    assert summary =~ "4096 bytes"
    assert summary =~ "judge.w8.example"
    assert {:error, :stale_revision} = JudgePut.apply(scope, params(args), %{})
    assert SystemOneProfiles.revision(@judge["name"]) == nil
  end

  test "card imports require a known routing profile and explicit null rates are accepted", %{
    token_scope: token_scope
  } do
    args = Map.put(@judge, "rates", nil)
    assert {:ok, _} = JudgePut.describe(token_scope, params(args))
    proposal = Map.put(args, "import_cards_from", "ixway/missing")
    assert {:error, message} = JudgePut.describe(token_scope, params(proposal))
    assert is_binary(message)
    assert SystemOneProfiles.revision(@judge["name"]) == nil
  end

  test "describes a new judge with its endpoint as egress and an absent fence", %{
    token_scope: token_scope
  } do
    assert {:ok, description} = JudgePut.describe(token_scope, params(@judge))
    assert description.label == "Create judge"
    assert description.before == "—"
    assert description.after =~ "endpoint w8-model-1"
    assert description.egress == ["judge.w8.example"]
    assert description.fence == %{"judge" => "w8-judge", "revision" => "absent"}
    assert Enum.join(description.consequences, " ") =~ "No routing profile uses this judge yet"
  end

  test "refuses what the Judges page refuses, and a secret the vault does not hold", %{
    token_scope: token_scope
  } do
    assert {:error, message} =
             JudgePut.describe(token_scope, params(Map.put(@judge, "model", "x-latest")))

    assert message =~ "latest and preview aliases are not supported"

    assert {:error, message} =
             JudgePut.describe(
               token_scope,
               params(Map.put(@judge, "credential", %{"secret" => "w8-not-stored"}))
             )

    assert message =~ "request_credential_entry"
  end

  test "apply saves as the assured approver with source mcp, once", %{
    scope: scope,
    token_scope: token_scope
  } do
    {:ok, %{fence: fence}} = JudgePut.describe(token_scope, params(@judge))
    assert {:error, :forbidden} = JudgePut.apply(token_scope, params(@judge), fence)
    assert {:ok, %{summary: summary}} = applied!(JudgePut.apply(scope, params(@judge), fence))
    assert summary =~ "Saved judge w8-judge"
    assert {:ok, %{"model" => "w8-model-1", "enabled" => false}} = Config.fetch("w8-judge")

    assert Repo.get_by(SettingChange, setting_key: Config.setting(), source: "mcp")
    assert {:error, :stale_revision} = JudgePut.apply(scope, params(@judge), fence)
  end

  test "a change keeps omitted fields, names what changes and fences on the judge", %{
    scope: scope,
    token_scope: token_scope
  } do
    create!(scope, token_scope)

    cards = [%{"backend" => "w7-local", "model" => "fast", "description" => "Quick and cheap."}]
    args = %{"name" => "w8-judge", "threshold" => 0.95, "cards" => cards}

    assert {:ok, description} = JudgePut.describe(token_scope, params(args))
    assert description.label == "Change judge"
    assert description.fence["revision"] == SystemOneProfiles.revision("w8-judge")
    text = Enum.join(description.consequences, " ")
    assert text =~ "Candidate threshold"
    assert text =~ "Capability cards"

    applied!(JudgePut.apply(scope, params(args), description.fence))

    assert {:ok, %{"threshold" => 0.95, "model" => "w8-model-1", "cards" => [_card]}} =
             Config.fetch("w8-judge")

    assert {:error, "The judge already reads that way."} =
             JudgePut.describe(token_scope, params(%{"name" => "w8-judge", "threshold" => 0.95}))
  end

  test "is refused when the judge changed after planning", %{
    scope: scope,
    token_scope: token_scope
  } do
    create!(scope, token_scope)
    args = %{"name" => "w8-judge", "threshold" => 0.95}
    {:ok, %{fence: fence}} = JudgePut.describe(token_scope, params(args))
    create!(scope, token_scope, %{"name" => "w8-judge", "threshold" => 0.8})
    assert {:error, :stale_revision} = JudgePut.apply(scope, params(args), fence)
  end

  describe "a routing profile's judge" do
    defp system_one(judge) do
      {:ok, params} =
        RoutingProfilePut.cast(%{
          "name" => "ixway/w8",
          "targets" => ["w7-local/fast", "w7-local/slow"],
          "strategy" => "system_one",
          "strategy_options" => %{"profile" => judge}
        })

      params
    end

    test "an unknown judge is refused with the names that exist", %{
      scope: scope,
      token_scope: token_scope
    } do
      create!(scope, token_scope)

      assert {:error, message} = RoutingProfilePut.describe(token_scope, system_one("jev"))
      assert message =~ ~s(No judge is named "jev")
      assert message =~ "Judges: w8-judge"
    end

    test "a judge.put earlier in the plan counts", %{token_scope: token_scope} do
      profile = system_one("w8-new")
      prior = [%{"kind" => "judge.put", "params" => params(%{@judge | "name" => "w8-new"})}]

      assert {:error, message} = RoutingProfilePut.describe(token_scope, profile)
      assert message =~ ~s(No judge is named "w8-new")

      assert {:ok, %{label: "Create routing profile"}} =
               RoutingProfilePut.describe(token_scope, profile, prior)
    end
  end
end
