defmodule Ixway.AskConfigurationTest do
  @moduledoc """
  Ask's live configuration reads: a setting is returned only in an area
  the asker may open, a secret says only whether it is set, the topology
  is a projection with no URL or credential, a host-hidden setting
  does not exist on a managed install, and a key's routing explanation is
  the one Routing › Routing policy shows.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.AskConfiguration
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Org.RoutingPolicy
  alias Ixway.Query.Scope

  @touched ~w(intelligence.connections ask.max_cost_usd_per_question extract.base_url extract.api_key_secret egress.pool_size)

  setup do
    cached = Enum.flat_map(@touched, &:ets.lookup(SettingsCache.table(), &1))
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)
    original_installation = Application.get_env(:ixway, Ixway.Installation)

    on_exit(fn ->
      Enum.each(@touched, &:ets.delete(SettingsCache.table(), &1))
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)
      Registry.reload()

      if original_installation,
        do: Application.put_env(:ixway, Ixway.Installation, original_installation),
        else: Application.delete_env(:ixway, Ixway.Installation)
    end)

    %{scope: Scope.universal()}
  end

  test "setup facts match visible readiness rows and a forged area list grants nothing" do
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    areas = ["instance", "setup", "pricing"]
    opts = %{areas: areas, scope: Scope.for_user(owner)}
    assert {:ok, %{rows: rows, steps: steps}} = AskConfiguration.setup_status(opts)
    assert Enum.map(rows, & &1.id) |> Enum.sort() == [:mail, :pricing]
    assert Enum.map(steps, & &1.id) == [:provider, :client, :first_request]
    assert Enum.all?(rows, &(Map.keys(&1) |> Enum.sort() == [:doc, :id, :state, :title]))
    assert {:error, _} = AskConfiguration.setup_status(%{opts | scope: Scope.for_user(member)})
    assert {:error, _} = AskConfiguration.setup_status(%{opts | areas: ["pricing"]})
  end

  defp settings(args, areas, scope) do
    {:ok, payload, keys} = AskConfiguration.get_settings(args, %{scope: scope, areas: areas})
    {payload, keys}
  end

  test "a key in an area the asker may open returns its value, source, control, unit and cite",
       %{scope: scope} do
    {:ok, _} = Settings.put("ask.max_cost_usd_per_question", 0.75, nil, "test")

    {payload, keys} =
      settings(%{"keys" => ["ask.max_cost_usd_per_question"]}, ["intelligence"], scope)

    assert keys == ["ask.max_cost_usd_per_question"]
    assert [setting] = payload.settings
    assert setting.value == 0.75
    assert setting.source == :store
    assert setting.control == :money
    assert setting.area == "intelligence"
    assert setting.cite == "setting:ask.max_cost_usd_per_question"
    assert payload.not_visible == 0
  end

  test "Ask can report connection count without sending private model or endpoint identifiers", %{
    scope: scope
  } do
    connection = %{
      "kind" => "network",
      "base_url" => "http://private-lab:8080",
      "model" => "lab-model",
      "dialect" => "openai_chat"
    }

    assert {:ok, _} = Settings.put("intelligence.connections", %{"lab-source" => connection})
    {payload, _} = settings(%{"keys" => ["intelligence.connections"]}, ["intelligence"], scope)
    assert [%{value: %{count: 1}}] = payload.settings
    refute String.contains?(Jason.encode!(payload), ["private-lab", "lab-model", "lab-source"])
  end

  test "a key in an area the asker cannot open is counted, never shown", %{scope: scope} do
    {:ok, _} = Settings.put("ask.max_cost_usd_per_question", 0.75, nil, "test")

    {payload, keys} =
      settings(
        %{"keys" => ["ask.max_cost_usd_per_question", "pricing.tariffs", "no.such_key"]},
        ["pricing"],
        scope
      )

    assert keys == ["pricing.tariffs"]
    assert Enum.map(payload.settings, & &1.key) == ["pricing.tariffs"]
    assert payload.not_visible == 1
    assert payload.unknown == ["no.such_key"]
    assert payload.note =~ "not visible to you"
    refute Jason.encode!(payload) =~ "0.75"
  end

  test "an area read returns that area's settings, or none and how many", %{scope: scope} do
    {open, _} = settings(%{"area" => "pricing"}, ["pricing"], scope)
    assert open.settings != []
    assert Enum.all?(open.settings, &(&1.area == "pricing"))

    {closed, keys} = settings(%{"area" => "intelligence"}, ["pricing"], scope)
    assert closed.settings == [] and keys == []
    assert closed.not_visible > 0
  end

  # Access's tabs admit separately, so a key on Access › Security needs that
  # tab, not only the Access page: a project admin opens Access for its
  # Credentials and must not read the sign-in policy through Ask.
  describe "a key on a tab with its own admission" do
    @authority_mfa "security.require_mfa_for_authority_roles"
    @control_mcp_oauth "security.control_mcp_oauth_enabled"

    defp pages(user), do: IxwayWeb.Configure.readable_pages(Ixway.Accounts.Scope.for_user(user))

    setup do
      on_exit(fn -> SettingsCache.delete(@authority_mfa) end)
      {:ok, _} = Settings.put(@authority_mfa, true, nil, "test")
      :ok
    end

    test "a project admin, who opens Access, is told it is not visible", %{scope: scope} do
      admin = user_fixture(%{role: "project_admin", people_read: false, content_read: false})

      {:ok, project} =
        Ixway.Execution.create_project(%{
          name: "Ask signin",
          slug: "ask-signin-#{System.unique_integer([:positive])}"
        })

      Repo.insert!(%Ixway.Accounts.AccessGrant{
        user_id: admin.id,
        project_id: project.id,
        role: "project_admin"
      })

      pages = pages(admin)
      assert "access" in pages

      {payload, keys} =
        settings(
          %{
            "keys" => [
              @authority_mfa,
              "security.require_mfa_for_all_roles",
              "security.browser_session_idle_minutes",
              @control_mcp_oauth
            ]
          },
          pages,
          scope
        )

      assert keys == []
      assert payload.not_visible == 4
      encoded = Jason.encode!(payload)
      refute encoded =~ @authority_mfa
      refute encoded =~ @control_mcp_oauth

      {area, _} = settings(%{"area" => "access"}, pages, scope)
      assert area.settings == []
      assert area.not_visible == 4
    end

    test "a security admin reads it", %{scope: scope} do
      pages = pages(user_fixture(%{role: "security_admin"}))

      {payload, keys} = settings(%{"keys" => [@authority_mfa, @control_mcp_oauth]}, pages, scope)
      assert Enum.sort(keys) == Enum.sort([@authority_mfa, @control_mcp_oauth])

      assert %{@authority_mfa => true, @control_mcp_oauth => false} =
               Map.new(payload.settings, &{&1.key, &1.value})
    end
  end

  test "a secret reference says whether it is set, never what it names", %{scope: scope} do
    {:ok, _} = Settings.put("extract.api_key_secret", "vault-entry-name", nil, "test")

    {payload, _} = settings(%{"keys" => ["extract.api_key_secret"]}, ["intelligence"], scope)

    assert [%{set: true} = setting] = payload.settings
    refute Map.has_key?(setting, :value)
    refute Jason.encode!(payload) =~ "vault-entry-name"
  end

  test "a URL loses its userinfo, query and fragment", %{scope: scope} do
    {:ok, _} =
      Settings.put(
        "extract.base_url",
        "https://user:hunter2@llm.example/v1?token=x#y",
        nil,
        "test"
      )

    {payload, _} = settings(%{"keys" => ["extract.base_url"]}, ["intelligence"], scope)

    assert [%{value: "https://llm.example/v1"}] = payload.settings
    refute Jason.encode!(payload) =~ "hunter2"
  end

  test "the topology is a projection: names, engines, models and strategies, no URLs or auth",
       %{scope: scope} do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "projection-backend",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "https://secret-host.example",
          auth: :none,
          models: ["projection-model"]
        }
      ],
      aliases: [],
      intents: [
        %{
          name: "ixway/projection-profile",
          capability: :standard,
          targets: [%{backend: "projection-backend", model: "projection-model"}],
          mode: :shadow
        }
      ]
    )

    Registry.reload()

    {payload, _} = settings(%{"keys" => ["gateway.topology"]}, ["instance"], scope)
    assert [%{value: value}] = payload.settings

    assert [%{id: "projection-backend", engine: :cloud, models: ["projection-model"]}] =
             value.backends

    assert [%{name: "ixway/projection-profile", mode: :shadow, pin: true, strategy: strategy}] =
             value.profiles

    assert is_binary(strategy)
    encoded = Jason.encode!(payload)
    refute encoded =~ "secret-host"
    refute encoded =~ "base_url"
    refute encoded =~ "auth"
  end

  test "a host-hidden setting does not exist on a managed install", %{scope: scope} do
    {standalone, _} = settings(%{"keys" => ["egress.pool_size"]}, ["instance"], scope)
    assert [%{key: "egress.pool_size"}] = standalone.settings

    Application.put_env(:ixway, Ixway.Installation, mode: :managed)

    {managed, keys} = settings(%{"keys" => ["egress.pool_size"]}, ["instance"], scope)
    assert managed.settings == [] and keys == []
    assert managed.unknown == ["egress.pool_size"]
    assert managed.not_visible == 0

    {area, _} = settings(%{"area" => "instance"}, ["instance"], scope)
    refute "egress.pool_size" in Enum.map(area.settings, & &1.key)
  end

  describe "get_routing_policy" do
    setup do
      owner = user_fixture(%{role: "owner"})
      name = "policy-key-#{System.unique_integer([:positive])}"
      {:ok, key, _token} = Keys.create_key(%{name: name})
      on_exit(fn -> Keys.revoke_key(name) end)
      %{owner: Scope.for_user(owner), key: key}
    end

    test "explains a key by name, as the Routing policy tab does", %{owner: scope, key: key} do
      assert {:ok, payload} =
               AskConfiguration.get_routing_policy(%{"key_name" => key.name}, %{
                 scope: scope,
                 areas: ["routing"]
               })

      {:ok, explanation} = RoutingPolicy.explain(key.id)
      assert payload.key.name == key.name
      assert payload.steps == Enum.map(explanation.steps, &RoutingPolicy.step_text/1)
      assert payload.result == %{goes_to: "requested_model"}
    end

    test "needs the Routing area, and names only the asker's keys", %{owner: scope, key: key} do
      assert {:error, message} =
               AskConfiguration.get_routing_policy(%{"key_name" => key.name}, %{
                 scope: scope,
                 areas: ["pricing"]
               })

      assert message =~ "Routing"

      member = Scope.for_user(user_fixture(%{role: "member"}))

      assert {:error, message} =
               AskConfiguration.get_routing_policy(%{"key_name" => key.name}, %{
                 scope: member,
                 areas: ["routing"]
               })

      assert message =~ "no key named"
    end
  end
end
