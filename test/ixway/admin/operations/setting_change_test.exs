defmodule Ixway.Admin.Operations.SettingChangeTest do
  @moduledoc """
  `setting.change` (ADR-0281 decision 5): which settings a plan may touch,
  the role check at planning, the before/after row the approval page shows,
  and the checked, fenced write the Configure pages also use.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.SettingChange
  alias Ixway.Admin.Plan
  alias Ixway.Commands
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.SettingChange, as: ChangeRow
  alias Ixway.Operator.{SettingPresentation, Settings, SettingsCache}

  @key "query.row_cap"
  @document_types [
    :json_object,
    :json_list,
    :gateway_topology,
    :family_list,
    :nullable_pinned_revision
  ]

  setup do
    cached = :ets.lookup(SettingsCache.table(), @key)
    :ets.delete(SettingsCache.table(), @key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), @key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  describe "which settings a plan may change" do
    test "every declared key is classified, and each excluded category is refused" do
      for definition <- Settings.definitions() do
        key = definition.key

        expected =
          cond do
            Settings.authority(key) == :configure_privacy -> :privacy
            String.starts_with?(key, "security.") -> :sign_in
            key == "gateway.topology" -> :topology
            key in ~w(pricing.tariffs routing.tariff_sources) -> :tariffs
            definition.control.control == :secret or String.ends_with?(key, "_secret") -> :secret
            definition.type == :nullable_url -> :egress_url
            key in ~w(intel.model_repo intel.cache_dir intel.params_filename) -> :host_reference
            definition.type in @document_types -> :document
            true -> nil
          end

        assert SettingChange.exclusion(key) == expected, "#{key}: #{inspect(expected)}"
        assert SettingChange.plannable?(key) == is_nil(expected), key
      end
    end

    test "the named egress, secret, tariff, topology and JSON settings are each excluded" do
      for key <-
            ~w(extract.base_url extract.gateway_url execution.export_endpoint metrics.otlp_endpoint),
          do: assert(SettingChange.exclusion(key) == :egress_url, key)

      for key <- ~w(extract.api_key_secret mailer.api_key_secret metrics.scrape_token_secret),
          do: assert(SettingChange.exclusion(key) == :secret, key)

      assert SettingChange.exclusion("gateway.topology") == :topology
      assert SettingChange.exclusion("pricing.tariffs") == :tariffs
      assert SettingChange.exclusion("routing.tariff_sources") == :tariffs
      assert SettingChange.exclusion("security.require_mfa_for_authority_roles") == :sign_in
      assert SettingChange.exclusion("gateway.raw_capture") == :privacy
      assert SettingChange.exclusion("analytics.plausible_endpoint") == :privacy

      for key <-
            ~w(routing.profiles classify.phrases inference_debt.downgrade_rules shaping.families intel.model_revision),
          do: assert(SettingChange.exclusion(key) == :document, key)

      assert SettingChange.exclusion("no.such_setting") == :unknown
      assert SettingChange.plannable?("semantic_cache.enabled")
      assert SettingChange.plannable?(@key)
    end

    test "a setting the environment sets cannot be planned" do
      %{env: env} = Enum.find(Settings.definitions(), &(&1.key == @key))
      assert is_binary(env)
      System.put_env(env, "77")
      on_exit(fn -> System.delete_env(env) end)

      refute SettingChange.plannable?(@key)
      assert {:ok, params} = SettingChange.cast(%{"key" => @key, "value" => 10})
      assert {:error, message} = SettingChange.describe(owner_scope(), params)
      assert message =~ env
    end

    test "a managed installation refuses a setting it hides from the customer" do
      key =
        Enum.find(
          Settings.keys(),
          &(SettingChange.exclusion(&1) == nil and Ixway.ManagedPolicy.presentation(&1) == :hidden)
        )

      assert key
      assert SettingChange.plannable?(key)

      previous = Application.get_env(:ixway, Ixway.Installation)
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:ixway, Ixway.Installation, previous),
          else: Application.delete_env(:ixway, Ixway.Installation)
      end)

      refute SettingChange.plannable?(key)
    end
  end

  describe "cast/1" do
    test "validates the value through the setting's own type" do
      assert {:ok, %{"key" => @key, "value" => 250}} =
               SettingChange.cast(%{"key" => @key, "value" => "250"})

      assert {:ok, %{"key" => @key, "reset" => true}} =
               SettingChange.cast(%{"key" => @key, "reset" => true})

      assert {:ok, %{"value" => "infinity"}} =
               SettingChange.cast(%{
                 "key" => "gateway.admission.max_in_flight",
                 "value" => "infinity"
               })

      assert {:error, message} = SettingChange.cast(%{"key" => @key, "value" => -1})
      assert message =~ @key

      assert {:error, message} =
               SettingChange.cast(%{"key" => "routing.unknown_model", "value" => "bogus"})

      assert message =~ "fail_open"

      assert {:error, _} = SettingChange.cast(%{"key" => @key, "value" => 1, "reset" => true})
      assert {:error, _} = SettingChange.cast(%{"key" => @key})
      assert {:error, _} = SettingChange.cast(%{"key" => @key, "value" => 1, "other" => 2})
      assert {:error, _} = SettingChange.cast(%{"value" => 1})
    end

    test "refuses excluded settings before reading any state" do
      assert {:error, message} =
               SettingChange.cast(%{"key" => "gateway.raw_capture", "value" => true})

      assert message =~ "privacy"

      assert {:error, message} =
               SettingChange.cast(%{
                 "key" => "extract.base_url",
                 "value" => "https://evil.example"
               })

      assert message =~ "URL"

      assert {:error, _} =
               SettingChange.cast(%{"key" => "metrics.otlp_bearer_secret", "value" => "x"})

      assert {:error, _} = SettingChange.cast(%{"key" => "no.such", "value" => 1})
    end
  end

  test "permitted?/2 follows the setting's Configure area, without needing assurance" do
    params = %{"key" => @key, "value" => 10}
    gateway = %{"key" => "semantic_cache.enabled", "value" => true}

    for role <- ~w(owner operator) do
      scope = unassured(role)
      assert SettingChange.permitted?(scope, params), role
      assert SettingChange.permitted?(scope, gateway), role
    end

    for role <- ~w(finance member project_admin analyst) do
      refute SettingChange.permitted?(unassured(role), params), role
      refute SettingChange.permitted?(unassured(role), gateway), role
    end

    refute SettingChange.permitted?(unassured("owner"), %{"key" => "gateway.raw_capture"})
  end

  describe "describe/2" do
    test "shows before and after in the setting's own terms and fences on its revision" do
      revision = Settings.revision(@key)
      {:ok, params} = SettingChange.cast(%{"key" => @key, "value" => 250})

      assert {:ok, row} = SettingChange.describe(owner_scope(), params)
      assert row.label == "Change setting"
      assert row.target =~ @key
      assert row.before == to_string(Settings.value!(@key))
      assert row.after == "250"
      assert row.fence == revision
      assert row.egress == []
    end

    test "carries the review dialog's consequence text, and says when a restart applies it" do
      {:ok, params} = SettingChange.cast(%{"key" => "semantic_cache.enabled", "value" => true})
      assert {:ok, row} = SettingChange.describe(owner_scope(), params)
      assert row.after == "on"

      assert row.consequences == [
               SettingPresentation.consequence("semantic_cache.enabled", true)
             ]

      {:ok, params} = SettingChange.cast(%{"key" => "intel.batch_size", "value" => 8})
      assert {:ok, row} = SettingChange.describe(owner_scope(), params)
      assert "Applies after the next restart." in row.consequences

      {:ok, params} = SettingChange.cast(%{"key" => @key, "reset" => true})

      assert {:ok, %{label: "Reset setting", after: "default"}} =
               SettingChange.describe(owner_scope(), params)
    end
  end

  describe "apply/3" do
    test "writes through the checked write with source mcp, linked to the applying plan" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, params} = SettingChange.cast(%{"key" => @key, "value" => 321})
      {:ok, %{fence: fence}} = SettingChange.describe(scope, params)
      plan = plan_fixture(owner)

      assert {:ok, %{summary: summary}} =
               Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
                 checked(scope, fn -> SettingChange.apply(scope, params, fence) end)
               end)

      assert summary =~ "321"
      assert Settings.value!(@key) == 321
      assert Settings.revision(@key) == fence + 1

      change =
        Repo.one!(
          from c in ChangeRow,
            where: c.setting_key == ^@key,
            order_by: [desc: c.inserted_at, desc: c.id],
            limit: 1
        )

      assert change.source == "mcp"
      assert change.plan_id == plan.id
      assert change.changed_by_id == owner.id
    end

    test "resets through the checked reset" do
      scope = owner_scope()
      {:ok, _} = Settings.put_checked(scope, @key, 99, Settings.revision(@key))
      {:ok, params} = SettingChange.cast(%{"key" => @key, "reset" => true})
      {:ok, %{fence: fence}} = SettingChange.describe(scope, params)

      assert {:ok, %{summary: summary}} =
               checked(scope, fn -> SettingChange.apply(scope, params, fence) end)

      assert summary =~ "default"
      refute Settings.value!(@key) == 99
    end

    test "is refused without fresh assurance, and nothing changes" do
      owner = user_fixture(%{role: "owner"})
      {:ok, params} = SettingChange.cast(%{"key" => @key, "value" => 444})
      {:ok, %{fence: fence}} = SettingChange.describe(Scope.for_user(owner), params)
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> SettingChange.apply(token_scope, params, fence) end)

      assert message =~ "sign-in"
      refute Settings.value!(@key) == 444
      assert Settings.revision(@key) == fence
    end

    test "is refused when the setting changed after the plan was described" do
      scope = owner_scope()
      {:ok, params} = SettingChange.cast(%{"key" => @key, "value" => 555})
      {:ok, %{fence: fence}} = SettingChange.describe(scope, params)
      {:ok, _} = Settings.put_checked(scope, @key, 111, fence)

      assert {:error, message} =
               checked(scope, fn -> SettingChange.apply(scope, params, fence) end)

      assert message =~ "changed after this plan was made"
      assert Settings.value!(@key) == 111
    end
  end

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)

  defp plan_fixture(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "plan",
        scopes: ["self:read"],
        all_projects: true
      })

    Repo.insert!(%Plan{
      user_id: user.id,
      token_id: token.id,
      token_revision: token.revision,
      title: "test plan",
      tier: 1,
      operations: [%{"kind" => "setting.change"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
