defmodule Ixway.Admin.Operations.ProviderAddTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands, EgressResolverStub}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.ProviderAdd
  alias Ixway.Admin.Plan
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.MCP.Tokens

  alias Ixway.Operator.{
    Connections,
    GatewayConfig,
    GatewayEditor,
    Secrets,
    SecretsCache,
    SettingChange,
    SettingsCache
  }

  @topology "gateway.topology"
  @secret "provider.w4-op-openai"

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

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w4-op-secret"})
    operator = user_fixture(%{role: "operator"})

    %{
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id})
    }
  end

  defp args(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "w4-openai",
        "provider" => "openai",
        "base_url" => "https://llm.w4.example.com/v1",
        "models" => ["gpt-4"],
        "secret" => @secret
      },
      overrides
    )
  end

  defp params(overrides \\ %{}) do
    {:ok, params} = ProviderAdd.cast(args(overrides))
    params
  end

  defp env_params(var) do
    {:ok, params} = ProviderAdd.cast(args() |> Map.delete("secret") |> Map.put("env", var))
    params
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w4", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Add a provider",
        tier: 2,
        operations: [%{"kind" => "provider.add"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end

  test "kind, tier and a closed input schema" do
    assert ProviderAdd.kind() == "provider.add"
    assert ProviderAdd.tier() == 2
    assert is_binary(ProviderAdd.summary())
    assert %{"additionalProperties" => false, "type" => "object"} = ProviderAdd.input_schema()
  end

  describe "cast/1" do
    test "normalises a secret reference" do
      assert {:ok, %{"id" => "w4-openai", "secret" => @secret, "models" => ["gpt-4"]}} =
               ProviderAdd.cast(args())
    end

    test "never accepts a raw key" do
      for field <- ~w(credential api_key key token) do
        assert {:error, message} = ProviderAdd.cast(Map.put(args(), field, "sk-raw-w4"))
        assert message =~ "never carries a provider key"
        refute message =~ "sk-raw-w4"
      end
    end

    test "needs exactly one credential reference and valid fields" do
      assert {:error, _} = ProviderAdd.cast(Map.delete(args(), "secret"))
      assert {:error, _} = ProviderAdd.cast(Map.put(args(), "env", "OPENAI_API_KEY"))
      assert {:error, _} = ProviderAdd.cast(args(%{"id" => "Not An ID"}))
      assert {:error, _} = ProviderAdd.cast(args(%{"base_url" => "ftp://example.com"}))
      assert {:error, _} = ProviderAdd.cast(args(%{"base_url" => "https://u:p@example.com"}))
      assert {:error, _} = ProviderAdd.cast(args(%{"models" => ["gpt-*"]}))
      assert {:error, _} = ProviderAdd.cast(Map.put(args(), "original_id", "x"))
    end

    test "refuses a base URL without the path its provider's API lives under" do
      # The end-to-end run: an OpenAI-style gateway at its root sent every
      # request to /responses instead of /v1/responses.
      assert {:error, message} =
               ProviderAdd.cast(args(%{"base_url" => "http://127.0.0.1:4000"}))

      assert message =~ "give base_url as http://127.0.0.1:4000/v1"
      assert {:error, _} = ProviderAdd.cast(args(%{"base_url" => "http://127.0.0.1:4000/"}))
      assert {:ok, _} = ProviderAdd.cast(args(%{"base_url" => "http://127.0.0.1:4000/v1"}))

      # A provider whose default endpoint has no path is not held to one.
      assert {:ok, _} =
               ProviderAdd.cast(
                 args(%{"provider" => "anthropic", "base_url" => "https://claude.example.com"})
               )
    end
  end

  test "OpenAI Chat takes a server root rather than a provider-native API base" do
    for url <- ["https://ollama.com", "https://ollama.com/", "https://llm.example/proxy"] do
      assert {:ok, %{"base_url" => ^url, "dialect" => "openai_chat"}} =
               ProviderAdd.cast(args(%{"base_url" => url, "dialect" => "openai_chat"}))
    end
  end

  test "an OpenAI Chat API prefix is carried to the connection it plans" do
    assert {:ok, %{"api_prefix" => "/api/paas/v4"} = params} =
             ProviderAdd.cast(
               args(%{
                 "provider" => "zai",
                 "dialect" => "openai_chat",
                 "base_url" => "https://api.z.ai/api/paas/v4",
                 "api_prefix" => "/api/paas/v4"
               })
             )

    assert {:ok, document} = GatewayEditor.add_backend(%{}, connection(params))
    [config] = GatewayConfig.to_runtime!(document)[:backends]
    backend = Backend.from_config!(config)
    assert backend.base_url == "https://api.z.ai"
    assert Backend.api_base_url(backend) == "https://api.z.ai/api/paas/v4"
  end

  test "the planned topology preserves a compatible transport for Gemini" do
    params =
      params(%{
        "provider" => "google",
        "dialect" => "openai_chat",
        "transport_provider" => "openai",
        "base_url" => "https://generativelanguage.googleapis.com",
        "api_prefix" => "/v1beta/openai"
      })

    assert {:ok, document} = ProviderAdd.topology(%{}, params)
    [config] = GatewayConfig.to_runtime!(document)[:backends]
    backend = Backend.from_config!(config)
    assert Backend.logical_provider(backend) == :google
    assert Backend.req_llm_provider(backend) == {:ok, :openai}
  end

  # The connection form fields `ProviderAdd` hands to `Connections`.
  defp connection(params) do
    %{
      "id" => params["id"],
      "provider" => params["provider"],
      "dialect" => params["dialect"],
      "engine" => "cloud",
      "base_url" => params["base_url"],
      "api_prefix" => params["api_prefix"],
      "models" => Enum.join(params["models"], ", "),
      "auth" => "secret",
      "secret" => params["secret"]
    }
  end

  describe "a server that takes no key" do
    defp keyless(overrides \\ %{}) do
      Map.merge(
        %{
          "id" => "w4-lmstudio",
          "provider" => "lmstudio",
          "base_url" => "http://100.64.0.10:1234/v1",
          "models" => ["qwen3.8-27b"],
          "unauthenticated" => true
        },
        overrides
      )
    end

    test "cast takes unauthenticated in place of a credential reference" do
      assert {:ok, %{"unauthenticated" => true} = params} = ProviderAdd.cast(keyless())
      refute Map.has_key?(params, "secret")
      refute Map.has_key?(params, "env")
    end

    test "cast refuses it beside a credential, without a base URL or with a scheme" do
      assert {:error, message} = ProviderAdd.cast(keyless(%{"secret" => @secret}))
      assert message =~ "not more"
      assert {:error, _} = ProviderAdd.cast(keyless(%{"env" => "OPENAI_API_KEY"}))
      assert {:error, message} = ProviderAdd.cast(Map.delete(keyless(), "base_url"))
      assert message =~ "base_url"
      assert {:error, message} = ProviderAdd.cast(keyless(%{"auth_scheme" => "bearer"}))
      assert message =~ "auth_scheme"
      assert {:error, _} = ProviderAdd.cast(keyless(%{"unauthenticated" => "yes"}))
    end

    test "a missing credential names every way to give one" do
      assert {:error, message} = ProviderAdd.cast(Map.delete(args(), "secret"))
      assert message =~ "request_credential_entry"
      assert message =~ "unauthenticated"
    end

    test "describe says no credential is sent, and still names the host", %{
      token_scope: token_scope
    } do
      {:ok, params} = ProviderAdd.cast(keyless())
      assert {:ok, description} = ProviderAdd.describe(token_scope, params)
      assert description.egress == ["100.64.0.10"]
      text = Enum.join(description.consequences, " ")
      assert text =~ "No credential is sent"
      refute text =~ "stored credential"
    end

    test "apply stores the provider with no authentication", %{
      scope: scope,
      token_scope: token_scope
    } do
      {:ok, params} = ProviderAdd.cast(keyless())
      {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params)

      assert {:ok, %{summary: "Added provider w4-lmstudio."}} =
               ProviderAdd.apply(scope, params, fence)

      assert [%{"id" => "w4-lmstudio", "auth" => "none"}] =
               Connections.stored_document()["backends"]
    end
  end

  test "permitted? by role, without assurance", %{token_scope: token_scope} do
    assert ProviderAdd.permitted?(token_scope, params())
    finance = user_fixture(%{role: "finance"})
    refute ProviderAdd.permitted?(Access.scope(%{id: finance.id}), params())
  end

  test "describe states the host, the credential and the fence", %{token_scope: token_scope} do
    assert {:ok, description} = ProviderAdd.describe(token_scope, params())
    assert description.before == "—"
    assert description.after == "w4-openai → https://llm.w4.example.com/v1"
    assert description.egress == ["llm.w4.example.com"]
    assert description.fence == %{"id_free" => "w4-openai"}
    text = Enum.join(description.consequences, " ")
    assert text =~ "llm.w4.example.com"
    assert text =~ @secret
    refute inspect(description) =~ "sk-w4-op-secret"
  end

  test "describe refuses an unknown secret and a taken id", %{
    token_scope: token_scope,
    scope: scope
  } do
    # Planning must not reveal which secrets exist; the approver's apply does.
    assert {:ok, _} = ProviderAdd.describe(token_scope, params(%{"secret" => "provider.nope"}))

    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params())
    assert {:ok, _} = ProviderAdd.apply(scope, params(), fence)
    assert {:error, message} = ProviderAdd.describe(token_scope, params())
    assert message =~ "already exists"
  end

  test "apply adds the provider as the assured approver, marked mcp under the plan", %{
    operator: operator,
    scope: scope,
    token_scope: token_scope
  } do
    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params())
    origin = plan_origin(operator)

    assert {:ok, %{summary: summary} = result} =
             Commands.with_origin(origin, fn -> ProviderAdd.apply(scope, params(), fence) end)

    assert summary =~ "w4-openai"
    refute Map.has_key?(result, :reveal)
    assert [%{"id" => "w4-openai"}] = Connections.stored_document()["backends"]

    assert %SettingChange{source: "mcp", plan_id: plan_id, changed_by_id: changed_by} =
             Repo.one(
               from c in SettingChange,
                 where: c.setting_key == @topology,
                 order_by: [desc: c.inserted_at, desc: c.id],
                 limit: 1
             )

    assert plan_id == origin.plan_id
    assert changed_by == operator.id
  end

  test "apply is refused without assurance and on a moved fence", %{
    scope: scope,
    token_scope: token_scope
  } do
    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params())
    assert {:error, :forbidden} = ProviderAdd.apply(token_scope, params(), fence)

    other = %{"id_free" => "w4-someone-else"}
    assert {:error, :stale_revision} = ProviderAdd.apply(scope, params(), other)
    assert Connections.stored_document()["backends"] in [nil, []]
  end

  test "an unrelated topology edit after planning does not make it stale", %{
    scope: scope,
    token_scope: token_scope
  } do
    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params())

    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "w4-unrelated",
          "provider" => "openai",
          "engine" => "cloud",
          "models" => "gpt-4",
          "auth" => "client_passthrough"
        },
        nil
      )

    assert {:ok, _} = ProviderAdd.apply(scope, params(), fence)
  end

  test "class declares a quality class for every listed model", %{
    scope: scope,
    token_scope: token_scope
  } do
    assert {:error, _} = ProviderAdd.cast(args(%{"class" => "huge"}))
    assert {:error, _} = ProviderAdd.cast(args(%{"class" => "standard", "models" => []}))

    with_class = params(%{"class" => "standard"})
    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, with_class)
    assert {:ok, _} = ProviderAdd.apply(scope, with_class, fence)

    assert [%{"backend" => "w4-openai", "model" => "gpt-4", "class" => "standard"}] =
             Connections.stored_document()["declared_capabilities"]
  end

  test "describe/3 sees a provider an earlier operation of the plan adds", %{
    token_scope: token_scope
  } do
    prior = [%{"kind" => "provider.add", "params" => params()}]
    assert {:error, message} = ProviderAdd.describe(token_scope, params(), prior)
    assert message =~ "already exists"
    assert {:ok, _} = ProviderAdd.describe(token_scope, params(%{"id" => "w4-second"}), prior)
  end

  test "an environment variable must resolve on a self-run install", %{token_scope: token_scope} do
    var = "IXWAY_W4_OP_KEY_#{System.unique_integer([:positive])}"
    env = env_params(var)

    # Planning is identical whether or not the variable exists (no oracle); the
    # approver's apply is where an unset variable is refused.
    assert {:ok, _} = ProviderAdd.describe(token_scope, env)

    System.put_env(var, "sk-w4-op-env")
    on_exit(fn -> System.delete_env(var) end)
    assert {:ok, description} = ProviderAdd.describe(token_scope, env)
    assert Enum.join(description.consequences, " ") =~ var
    refute inspect(description) =~ "sk-w4-op-env"
  end

  test "planning does not reveal whether a variable or secret exists; apply does", %{
    token_scope: token_scope,
    scope: scope
  } do
    unset = env_params("IXWAY_W4_OP_NEVER_SET_#{System.unique_integer([:positive])}")
    missing = params(%{"secret" => "provider.nope"})

    # Identical plan-time outcome for a name that exists and one that does not.
    assert {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, unset)
    assert {:ok, %{fence: missing_fence}} = ProviderAdd.describe(token_scope, missing)

    # The human approver's apply carries the specific refusal.
    assert {:error, message} = ProviderAdd.apply(scope, unset, fence)
    assert message =~ "is not set"
    assert {:error, message} = ProviderAdd.apply(scope, missing, missing_fence)
    assert message =~ "No stored provider credential"
  end

  test "a variable Ixway owns is refused at plan and apply, set or not", %{
    token_scope: token_scope,
    scope: scope
  } do
    {:ok, %{fence: fence}} = ProviderAdd.describe(token_scope, params())

    for var <-
          ~w(SECRET_KEY_BASE DATABASE_URL RELEASE_COOKIE IXWAY_ENCRYPTION_KEYS IXWAY_ADMIN_TOKEN) do
      reserved = env_params(var)
      previous = System.get_env(var)
      System.put_env(var, "sk-w4-reserved-value")

      on_exit(fn ->
        if previous, do: System.put_env(var, previous), else: System.delete_env(var)
      end)

      assert {:error, message} = ProviderAdd.describe(token_scope, reserved)
      assert message =~ "Ixway's own settings"
      assert {:error, message} = ProviderAdd.apply(scope, reserved, fence)
      assert message =~ "Ixway's own settings"
    end

    assert Connections.stored_document()["backends"] in [nil, []]
  end

  describe "on a managed install" do
    setup do
      Application.put_env(:ixway, Ixway.Installation, mode: :managed)
      EgressResolverStub.install()
      :ok
    end

    test "an environment variable is refused", %{token_scope: token_scope} do
      System.put_env("IXWAY_W4_OP_MANAGED", "sk-host")
      on_exit(fn -> System.delete_env("IXWAY_W4_OP_MANAGED") end)
      env = env_params("IXWAY_W4_OP_MANAGED")
      assert {:error, message} = ProviderAdd.describe(token_scope, env)
      assert message =~ "managed installation"
    end

    test "EgressGuard refuses a private host at planning and again at apply", %{
      scope: scope,
      token_scope: token_scope
    } do
      EgressResolverStub.answer("llm.w4.example.com", [{8, 8, 8, 8}])

      assert {:ok, %{fence: fence, egress: ["llm.w4.example.com"]}} =
               ProviderAdd.describe(token_scope, params())

      # The name rebinds to a private address after planning.
      EgressResolverStub.answer("llm.w4.example.com", [{10, 0, 0, 8}])
      assert {:error, message} = ProviderAdd.describe(token_scope, params())
      assert message =~ "base URL is refused"

      assert {:error, message} = ProviderAdd.apply(scope, params(), fence)
      assert message =~ "base URL is refused"
      assert Connections.stored_document()["backends"] in [nil, []]
    end
  end
end
