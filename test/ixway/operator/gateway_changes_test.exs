defmodule Ixway.Operator.GatewayChangesTest do
  @moduledoc """
  The checked topology writers a Configure page and a control-MCP plan share
  (ADR-0281 decision 5): authority with assurance, fences under the
  topology lock, managed egress checks and the change log's source.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands, EgressResolverStub}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plan
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.Tokens

  alias Ixway.Operator.{
    Connections,
    GatewayChanges,
    Secrets,
    SecretsCache,
    SettingChange,
    Settings,
    SettingsCache
  }

  @topology "gateway.topology"
  @secret "provider.w4-core-openai"

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    installation = Application.get_env(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      SecretsCache.delete(@secret)
      Application.put_env(:ixway, Ixway.Gateway, gateway)

      if installation,
        do: Application.put_env(:ixway, Ixway.Installation, installation),
        else: Application.delete_env(:ixway, Ixway.Installation)

      Registry.reload()
    end)

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w4-core"})
    operator = user_fixture(%{role: "operator"})
    %{scope: Scope.for_user(operator), operator: operator}
  end

  defp provider(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "w4-openai",
        "provider" => "openai",
        "engine" => "cloud",
        "models" => "gpt-4",
        "auth" => "secret",
        "secret" => @secret,
        "auth_scheme" => "recommended"
      },
      overrides
    )
  end

  defp managed! do
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)
    EgressResolverStub.install()
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w4", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "W4 core",
        tier: 2,
        operations: [%{"kind" => "provider.add"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end

  describe "add_provider/3" do
    test "adds a provider as an assured operator", %{scope: scope} do
      assert {:ok, document} = GatewayChanges.add_provider(scope, provider())
      assert [%{"id" => "w4-openai", "auth" => %{"secret" => @secret}}] = document["backends"]
    end

    test "refuses a scope without fresh assurance or without the role", %{operator: operator} do
      sessionless = Access.scope(%{id: operator.id})
      assert GatewayChanges.permitted?(sessionless)
      assert {:error, :forbidden} = GatewayChanges.add_provider(sessionless, provider())

      finance = Scope.for_user(user_fixture(%{role: "finance"}))
      refute GatewayChanges.permitted?(finance)
      assert {:error, :forbidden} = GatewayChanges.add_provider(finance, provider())
      assert Connections.stored_document()["backends"] in [nil, []]
    end

    test "a plan refuses a new or raw credential; the page may store one", %{scope: scope} do
      new_secret = provider(%{"auth" => "new_secret", "credential" => "sk-raw-w4"})

      assert {:error, message} = GatewayChanges.add_provider(scope, new_secret)
      assert message =~ "never carries a provider key"

      assert {:error, message} =
               GatewayChanges.add_provider(scope, Map.delete(new_secret, "credential"))

      assert message =~ "cannot store a new credential"

      assert {:ok, document} = GatewayChanges.add_provider(scope, new_secret, mode: :page)
      assert hd(document["backends"])["auth"]["secret"] =~ "provider.w4-openai."
    end

    test "a plan names an existing provider secret", %{scope: scope} do
      assert {:error, message} =
               GatewayChanges.add_provider(scope, provider(%{"secret" => "provider.missing"}))

      assert message =~ "No stored provider credential"
    end

    test "on a self-run install an environment variable must resolve now", %{scope: scope} do
      var = "IXWAY_W4_CORE_KEY_#{System.unique_integer([:positive])}"
      env = provider(%{"auth" => "env", "credential_env" => var})

      assert {:error, message} = GatewayChanges.add_provider(scope, env)
      assert message =~ "is not set"
      refute message =~ "sk-"

      System.put_env(var, "sk-w4-env-value")
      on_exit(fn -> System.delete_env(var) end)
      assert {:ok, document} = GatewayChanges.add_provider(scope, env)
      assert hd(document["backends"])["auth"]["env"] == var
      refute inspect(document) =~ "sk-w4-env-value"
    end

    test "a managed install refuses an environment reference and a private base URL", %{
      scope: scope
    } do
      managed!()
      EgressResolverStub.answer("w4-private.example.com", [{10, 0, 0, 9}])
      var = "IXWAY_W4_MANAGED_KEY"
      System.put_env(var, "sk-w4-host")
      on_exit(fn -> System.delete_env(var) end)

      assert {:error, message} =
               GatewayChanges.check_provider(
                 provider(%{"auth" => "env", "credential_env" => var})
               )

      assert message =~ "managed installation"

      private = provider(%{"base_url" => "https://w4-private.example.com/v1"})
      assert {:error, message} = GatewayChanges.check_provider(private)
      assert message =~ "base URL is refused"
      assert {:error, message} = GatewayChanges.add_provider(scope, private)
      assert message =~ "base URL is refused"
    end

    test "fences on a free id, not on the document's revision", %{scope: scope} do
      # Another edit to the topology does not make an addition stale.
      {:ok, _} =
        Connections.add_provider(
          provider(%{"id" => "w4-other", "auth" => "client_passthrough"}),
          nil
        )

      assert {:ok, _} = GatewayChanges.add_provider(scope, provider())
      assert {:error, message} = GatewayChanges.add_provider(scope, provider())
      assert message =~ "already exists"
      assert {:error, message} = GatewayChanges.check_provider(provider())
      assert message =~ "already exists"
    end

    test "inside a plan, writes are marked mcp and earlier ones do not stale later ones", %{
      scope: scope,
      operator: operator
    } do
      revision = Settings.revision(@topology)
      origin = plan_origin(operator)

      Commands.with_origin(origin, fn ->
        assert {:ok, _} = GatewayChanges.add_provider(scope, provider())

        assert {:ok, _} =
                 GatewayChanges.add_provider(scope, provider(%{"id" => "w4-openai-2"}))
      end)

      changes =
        Repo.all(
          from c in SettingChange,
            where: c.setting_key == @topology and c.plan_id == ^origin.plan_id
        )

      assert length(changes) == 2
      assert Enum.all?(changes, &(&1.source == "mcp"))
      assert Settings.revision(@topology) == revision + 2
    end

    test "states the destination host, the credential and who can reach it" do
      assert {:ok, backend} =
               GatewayChanges.check_provider(
                 provider(%{"base_url" => "https://llm.w4.example.com/v1"})
               )

      assert GatewayChanges.destination_host(backend) == "llm.w4.example.com"
      consequences = Enum.join(GatewayChanges.provider_consequences(backend), " ")
      assert consequences =~ "go to llm.w4.example.com"
      assert consequences =~ @secret
      assert consequences =~ "No routing profile sends traffic here"

      assert {:ok, default} = GatewayChanges.check_provider(provider())
      assert GatewayChanges.destination_host(default) == "api.openai.com"
    end
  end

  describe "models" do
    setup %{scope: scope} do
      {:ok, _} = GatewayChanges.add_provider(scope, provider())

      {:ok, candidates} =
        GatewayChanges.enable_candidates(Connections.stored_document(), "w4-openai")

      %{candidates: candidates}
    end

    test "candidates are catalogue models the backend does not serve", %{candidates: candidates} do
      assert candidates != []
      refute "gpt-4" in candidates
    end

    test "enables catalogue models under a matching fence", %{
      scope: scope,
      candidates: [model | _]
    } do
      document = Connections.stored_document()
      assert {:ok, fence} = GatewayChanges.check_enable(document, "w4-openai", [model])
      assert {:ok, saved} = GatewayChanges.enable_models(scope, "w4-openai", [model], fence)
      assert model in hd(saved["backends"])["models"]
    end

    test "refuses a wildcard, an unknown model and one already enabled", %{candidates: _} do
      document = Connections.stored_document()
      assert {:error, msg} = GatewayChanges.check_enable(document, "w4-openai", ["gpt-*"])
      assert msg =~ "wildcard"
      assert {:error, msg} = GatewayChanges.check_enable(document, "w4-openai", ["no-such-w4"])
      assert msg =~ "not in w4-openai's provider catalogue"
      assert {:error, msg} = GatewayChanges.check_enable(document, "w4-openai", ["gpt-4"])
      assert msg =~ "already enabled"
      assert {:error, _} = GatewayChanges.check_enable(document, "w4-missing", ["gpt-4"])
    end

    test "a moved review revision is refused", %{scope: scope, candidates: [model | _]} do
      assert {:error, :stale_revision} =
               GatewayChanges.enable_models(scope, "w4-openai", [model], %{model => "moved"})

      refute model in hd(Connections.stored_document()["backends"])["models"]
    end

    test "a page's model change goes through the same checked write", %{
      scope: scope,
      operator: operator
    } do
      document = Connections.stored_document()
      revision = GatewayChanges.model_review_revision(document, "w4-openai", "gpt-4")

      sessionless = Access.scope(%{id: operator.id})

      assert {:error, :forbidden} =
               GatewayChanges.save_model_change(
                 sessionless,
                 "w4-openai",
                 "gpt-4",
                 %{"class" => "frontier"},
                 revision
               )

      assert {:ok, _} =
               GatewayChanges.save_model_change(
                 scope,
                 "w4-openai",
                 "gpt-4",
                 %{"class" => "frontier"},
                 revision
               )

      assert {:error, :stale_revision} =
               GatewayChanges.save_model_change(
                 scope,
                 "w4-openai",
                 "gpt-4",
                 %{"class" => "light"},
                 revision
               )
    end

    test "consequences are the page's text" do
      assert GatewayChanges.model_consequences(%{"enabled" => true}, %{"enabled" => false}) == [
               "Clients can request this model here. It joins a routing profile only when you add it."
             ]
    end
  end
end
