defmodule Ixway.Admin.Operations.ProviderUpdateTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands, EgressResolverStub}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plan}
  alias Ixway.Admin.Operations.ProviderUpdate
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.Tokens

  alias Ixway.Operator.{
    Connections,
    GatewayChanges,
    Secrets,
    SecretsCache,
    SettingChange,
    SettingsCache
  }

  @topology "gateway.topology"
  @secret "provider.w9-op-openai"
  @other_secret "provider.w9-op-other"

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    installation = Application.get_env(:ixway, Ixway.Installation)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      SecretsCache.delete(@secret)
      SecretsCache.delete(@other_secret)
      Application.put_env(:ixway, Ixway.Gateway, gateway)

      if installation,
        do: Application.put_env(:ixway, Ixway.Installation, installation),
        else: Application.delete_env(:ixway, Ixway.Installation)

      Registry.reload()
    end)

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w9-op"})
    {:ok, _} = Secrets.put(%{name: @other_secret, purpose: "provider", credential: "sk-w9-op2"})

    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "w9-openai",
          "provider" => "openai",
          "engine" => "cloud",
          "base_url" => "https://old.w9.example.com/v1",
          "models" => "gpt-4",
          "auth" => "secret",
          "secret" => @secret,
          "auth_scheme" => "recommended"
        },
        nil
      )

    operator = user_fixture(%{role: "operator"})

    %{
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id})
    }
  end

  defp params(args) do
    {:ok, params} = ProviderUpdate.cast(Map.put(args, "id", "w9-openai"))
    params
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w9", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Change a provider",
        tier: 2,
        operations: [%{"kind" => "provider.update"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end

  test "is registered, Tier 2 and organization-wide" do
    assert {:ok, ProviderUpdate} = Operations.fetch("provider.update")
    assert ProviderUpdate.tier() == 2
    refute Operations.project_bound?("provider.update")
    assert ProviderUpdate.input_schema()["required"] == ["id"]
  end

  describe "cast/1" do
    test "keeps the fields it changes" do
      assert {:ok, %{"id" => "w9-openai", "base_url" => "https://new.w9.example.com/v1"}} =
               ProviderUpdate.cast(%{
                 "id" => "w9-openai",
                 "base_url" => "https://new.w9.example.com/v1"
               })

      assert {:ok, %{"secret" => @other_secret, "label" => "W9"}} =
               ProviderUpdate.cast(%{
                 "id" => "w9-openai",
                 "secret" => @other_secret,
                 "label" => "W9"
               })
    end

    test "refuses a key, unknown fields, no change and a bad URL" do
      assert {:error, message} = ProviderUpdate.cast(%{"id" => "w9-openai", "api_key" => "sk-x"})
      assert message =~ "never carries a provider key"
      refute message =~ "sk-x"

      assert {:error, "Unknown field: original_id."} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "original_id" => "w9-other"})

      assert {:error, message} = ProviderUpdate.cast(%{"id" => "w9-openai"})
      assert message =~ "Give a field to change: base_url, label, provider"
      assert message =~ "subscription"

      assert {:error, _} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "base_url" => "ftp://x.example.com"})

      assert {:error, message} =
               ProviderUpdate.cast(%{
                 "id" => "w9-openai",
                 "base_url" => "https://user:pw@x.example.com/v1"
               })

      assert message =~ "never carries credentials"

      assert {:error, _} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "secret" => "a", "env" => "B"})

      assert {:error, _} = ProviderUpdate.cast(%{"base_url" => "https://x.example.com/v1"})
    end
  end

  describe "cast/1 for connection fields" do
    test "keeps provider, dialect, prefix, encoder, models and model selection" do
      assert {:ok,
              %{
                "provider" => "ollama_cloud",
                "dialect" => "",
                "api_prefix" => "/v1",
                "transport_provider" => "openai",
                "models" => ["glm-5.3", "kimi-k2.6"],
                "model_selection" => "selected"
              }} =
               ProviderUpdate.cast(%{
                 "id" => "w9-openai",
                 "provider" => "ollama_cloud",
                 "dialect" => "",
                 "api_prefix" => "/v1",
                 "transport_provider" => "openai",
                 "models" => ["glm-5.3", "kimi-k2.6", "glm-5.3"],
                 "model_selection" => "selected"
               })

      assert {:ok, %{"models" => []}} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "models" => []})
    end

    test "refuses a malformed provider, model list or selection" do
      for provider <- [nil, "", "Ollama Cloud", 7] do
        assert {:error, message} =
                 ProviderUpdate.cast(%{"id" => "w9-openai", "provider" => provider})

        assert message =~ "catalogue provider type"
      end

      assert {:error, "List exact model IDs, without wildcards."} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "models" => ["glm-*"]})

      assert {:error, "Give models as a list of model IDs."} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "models" => "glm-5.3"})

      assert {:error, "Give model_selection as all or selected."} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "model_selection" => "some"})

      assert {:error, "Give dialect as text."} =
               ProviderUpdate.cast(%{"id" => "w9-openai", "dialect" => 1})
    end
  end

  test "permitted? needs the role, not assurance", %{token_scope: token_scope} do
    assert ProviderUpdate.permitted?(token_scope, %{})
    assert ProviderUpdate.may_plan?(token_scope)
    finance = Access.scope(%{id: user_fixture(%{role: "finance"}).id})
    refute ProviderUpdate.permitted?(finance, %{})
  end

  describe "describe/2" do
    test "states the old and new endpoint, the credential and egress", %{scope: scope} do
      assert {:ok, description} =
               ProviderUpdate.describe(
                 scope,
                 params(%{"base_url" => "https://new.w9.example.com/v1"})
               )

      assert description.label == "Change provider"
      assert description.before == "w9-openai → https://old.w9.example.com/v1"
      assert description.after == "w9-openai → https://new.w9.example.com/v1"
      assert description.egress == ["new.w9.example.com"]

      assert description.fence == %{
               "backend" => "w9-openai",
               "revision" =>
                 GatewayChanges.backend_revision(Connections.stored_document(), "w9-openai")
             }

      text = Enum.join(description.consequences, " ")
      assert text =~ "go to new.w9.example.com instead of old.w9.example.com"
      assert text =~ "The stored credential #{@secret} is sent to new.w9.example.com"
      assert text =~ "finish there"
      refute inspect(description) =~ "sk-w9"
    end

    test "a label change has no egress; a credential change names both", %{scope: scope} do
      assert {:ok, %{egress: [], before: before, after: after_text}} =
               ProviderUpdate.describe(scope, params(%{"label" => "W9"}))

      assert after_text =~ "label W9"
      assert before =~ "label —"

      assert {:ok, %{egress: ["old.w9.example.com"], after: after_text}} =
               ProviderUpdate.describe(scope, params(%{"secret" => @other_secret}))

      assert after_text =~ "credential #{@other_secret}"
    end

    test "refuses an unknown provider, a missing secret and a path-less URL", %{scope: scope} do
      {:ok, unknown} = ProviderUpdate.cast(%{"id" => "w9-missing", "label" => "x"})

      assert {:error, "No provider has the ID w9-missing."} =
               ProviderUpdate.describe(scope, unknown)

      # Planning must not reveal which secrets exist; the approver's apply does.
      assert {:ok, _} =
               ProviderUpdate.describe(scope, params(%{"secret" => "provider.missing"}))

      assert {:error, message} =
               ProviderUpdate.describe(
                 scope,
                 params(%{"base_url" => "https://new.w9.example.com"})
               )

      assert message =~ "/v1"
    end

    test "a managed install refuses a private new host and an env reference", %{scope: scope} do
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)
      EgressResolverStub.install()
      EgressResolverStub.answer("old.w9.example.com", [{93, 184, 216, 34}])
      EgressResolverStub.answer("private.w9.example.com", [{10, 0, 0, 7}])

      assert {:error, message} =
               ProviderUpdate.describe(
                 scope,
                 params(%{"base_url" => "https://private.w9.example.com/v1"})
               )

      assert message =~ "base URL is refused"

      assert {:error, message} = ProviderUpdate.describe(scope, params(%{"env" => "W9_KEY"}))
      assert message =~ "managed installation"
    end
  end

  test "repairs an OpenAI Chat API base using the existing backend's dialect", %{
    scope: scope,
    operator: operator
  } do
    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "w9-chat",
          "provider" => "openai",
          "dialect" => "openai_chat",
          "engine" => "cloud",
          "base_url" => "https://ollama.com/v1",
          "models" => "glm-5.3-flash",
          "auth" => "secret",
          "secret" => @secret
        },
        nil
      )

    {:ok, repair} =
      ProviderUpdate.cast(%{"id" => "w9-chat", "base_url" => "https://ollama.com"})

    assert {:ok, %{fence: fence}} = ProviderUpdate.describe(scope, repair)

    assert {:ok, _} =
             Commands.with_origin(plan_origin(operator), fn ->
               ProviderUpdate.apply(scope, repair, fence)
             end)

    assert %{"base_url" => "https://ollama.com", "dialect" => "openai_chat"} =
             GatewayChanges.backend(Connections.stored_document(), "w9-chat")
  end

  describe "provider and pricing changes" do
    setup do
      # Created before the wizard recorded a provider: no price scope.
      {:ok, _} =
        Connections.add_provider(
          %{
            "id" => "w9-ollama",
            "dialect" => "openai_chat",
            "engine" => "cloud",
            "base_url" => "https://ollama.com",
            "models" => "glm-5.3, deepseek-v4-pro",
            "auth" => "secret",
            "secret" => @secret,
            "auth_scheme" => "bearer"
          },
          nil
        )

      Registry.reload()
      :ok
    end

    defp ollama(args) do
      {:ok, params} = ProviderUpdate.cast(Map.put(args, "id", "w9-ollama"))
      params
    end

    defp describe_text(scope, args) do
      {:ok, description} = ProviderUpdate.describe(scope, ollama(args))
      {description, Enum.join(description.consequences, " ")}
    end

    test "marks a subscription and sets its provider in one plan", %{
      scope: scope,
      operator: operator
    } do
      args = %{"provider" => "ollama_cloud", "subscription" => %{"quota" => "optional"}}
      {description, text} = describe_text(scope, args)

      assert description.before =~ "provider none"
      assert description.after =~ "provider ollama_cloud"
      assert description.after =~ "subscription "
      assert text =~ "Its price scope moves from no provider to ollama_cloud"
      assert text =~ "This backend becomes a subscription: its requests record no per-token spend"
      assert text =~ "unpriced, the fee not split per request"
      assert text =~ "estimated against the ollama_cloud catalogue"
      # A subscription is not priced by catalogue rows, so none "now apply".
      refute text =~ "now apply to this backend"

      assert {:ok, _} =
               Commands.with_origin(plan_origin(operator), fn ->
                 ProviderUpdate.apply(scope, ollama(args), description.fence)
               end)

      assert %{"provider" => "ollama_cloud", "subscription" => %{"quota" => "optional"}} =
               GatewayChanges.backend(Connections.stored_document(), "w9-ollama")
    end

    test "a provider without a subscription says which catalogue prices now apply", %{
      scope: scope
    } do
      {_description, text} = describe_text(scope, %{"provider" => "ollama_cloud"})

      assert text =~ "Catalogue prices for 1 model now apply to this backend: glm-5.3."
      assert text =~ "Refresh provider pricing loads them"
      assert text =~ "If this backend is a flat-rate plan, set its subscription policy"
      assert text =~ "No catalogue price under ollama_cloud matches 1 model: deepseek-v4-pro."
      refute text =~ "becomes a subscription"
    end

    test "removing a subscription says requests now record per-token spend", %{scope: scope} do
      {:ok, _} =
        GatewayChanges.update_provider(
          scope,
          "w9-ollama",
          %{
            "id" => "w9-ollama",
            "provider" => "ollama_cloud",
            "subscription_policy" => %{"quota" => "optional"}
          },
          GatewayChanges.backend_revision(Connections.stored_document(), "w9-ollama"),
          mode: :page
        )

      {_description, text} = describe_text(scope, %{"subscription" => nil})

      assert text =~
               "This backend is not a subscription: these requests will now record " <>
                 "per-token spend from the price table."

      assert text =~ "Catalogue prices for 1 model now apply to this backend: glm-5.3."
      refute text =~ "price scope moves"

      {_description, text} = describe_text(scope, %{"provider" => "openai"})
      assert text =~ "will now be estimated against the openai catalogue"
      refute text =~ "becomes a subscription"
    end

    test "a change that does not touch pricing says nothing about it", %{scope: scope} do
      {_description, text} = describe_text(scope, %{"label" => "Ollama"})
      refute text =~ "price"
      refute text =~ "subscription"
    end

    test "model list, selection and encoder changes are planned and applied", %{
      scope: scope,
      operator: operator
    } do
      args = %{"models" => ["glm-5.3"], "transport_provider" => "openai"}
      {description, text} = describe_text(scope, args)

      assert description.after =~ "models glm-5.3"
      assert description.after =~ "encoder openai"
      assert text =~ "It serves glm-5.3."
      assert text =~ "sent as provider none, format openai_chat, encoder openai"

      assert {:ok, _} =
               Commands.with_origin(plan_origin(operator), fn ->
                 ProviderUpdate.apply(scope, ollama(args), description.fence)
               end)

      assert %{"models" => ["glm-5.3"], "transport_provider" => "openai"} =
               GatewayChanges.backend(Connections.stored_document(), "w9-ollama")

      assert {:error, message} =
               ProviderUpdate.describe(scope, ollama(%{"model_selection" => "all"}))

      assert message =~ "model_selection applies to a subscription connection"

      args = %{"subscription" => %{"quota" => "optional"}, "model_selection" => "selected"}
      {description, _text} = describe_text(scope, args)

      assert {:ok, _} =
               Commands.with_origin(plan_origin(operator), fn ->
                 ProviderUpdate.apply(scope, ollama(args), description.fence)
               end)

      assert %{"subscription" => %{"model_selection" => "selected"}} =
               GatewayChanges.backend(Connections.stored_document(), "w9-ollama")

      {_description, text} = describe_text(scope, %{"model_selection" => "all"})
      assert text =~ "It enables all models returned by successful account model discovery"
    end

    test "a dialect change rechecks the endpoint path", %{scope: scope} do
      assert {:error, message} =
               ProviderUpdate.describe(
                 scope,
                 ollama(%{"provider" => "openai", "dialect" => ""})
               )

      assert message =~ "openai endpoints serve their API under /v1"

      assert {:ok, _} =
               ProviderUpdate.describe(
                 scope,
                 ollama(%{
                   "provider" => "openai",
                   "dialect" => "",
                   "base_url" => "https://ollama.com/v1"
                 })
               )
    end

    test "a managed install rechecks the host when the provider changes", %{scope: scope} do
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)
      EgressResolverStub.install()
      EgressResolverStub.answer("old.w9.example.com", [{10, 0, 0, 7}])

      # The connection's own check refuses before the document's managed policy.
      assert {:error, "The provider's base URL is refused: " <> _} =
               ProviderUpdate.describe(scope, params(%{"provider" => "anthropic"}))
    end
  end

  describe "apply/3" do
    test "commits through the checked writer, marked mcp", %{scope: scope, operator: operator} do
      params = params(%{"base_url" => "https://new.w9.example.com/v1", "secret" => @other_secret})
      {:ok, %{fence: fence}} = ProviderUpdate.describe(scope, params)
      origin = plan_origin(operator)

      assert {:ok, %{summary: "Changed provider w9-openai."}} =
               Commands.with_origin(origin, fn -> ProviderUpdate.apply(scope, params, fence) end)

      assert [
               %{
                 "base_url" => "https://new.w9.example.com/v1",
                 "auth" => %{"secret" => @other_secret}
               }
             ] =
               Connections.stored_document()["backends"]

      assert [%SettingChange{source: "mcp"}] =
               Repo.all(
                 from c in SettingChange,
                   where: c.setting_key == @topology and c.plan_id == ^origin.plan_id
               )
    end

    test "refuses a stale fence and an unassured scope", %{
      scope: scope,
      token_scope: token_scope
    } do
      params = params(%{"label" => "W9"})
      {:ok, %{fence: fence}} = ProviderUpdate.describe(scope, params)
      assert {:error, :forbidden} = ProviderUpdate.apply(token_scope, params, fence)

      {:ok, _} = ProviderUpdate.apply(scope, params(%{"label" => "Other"}), fence)
      assert {:error, :stale_revision} = ProviderUpdate.apply(scope, params, fence)
      assert {:error, :stale_revision} = ProviderUpdate.apply(scope, params, %{})
    end
  end
end
