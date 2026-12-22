defmodule Ixway.ManagedCredentialBoundaryTest do
  use Ixway.DataCase, async: false

  alias Ixway.Egress.ReqLLM, as: EgressReqLLM
  alias Ixway.Egress.Request
  alias Ixway.EgressResolverStub
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.ManagedPolicy

  alias Ixway.Operator.{
    Connections,
    GatewayConfig,
    ModelDiscovery,
    Secret,
    Secrets,
    SecretsCache,
    Settings,
    SettingsCache,
    SystemOneProfiles
  }

  alias Ixway.Routing.Intelligence.Client, as: JudgeClient
  alias Ixway.Routing.Intelligence.Config, as: JudgeConfig

  @topology "gateway.topology"
  @judges "routing.system_one.profiles"
  @host "deployment.credential_boundary"
  @export "credential_boundary_export"
  @customer "credential_boundary_customer"
  @sentinel "synthetic-credential-boundary-value"

  setup do
    installation = Application.get_env(:ixway, Ixway.Installation)
    policy = Application.get_env(:ixway, ManagedPolicy, [])
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)
    Application.put_env(:ixway, ManagedPolicy, settings: %{})
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    EgressResolverStub.install()
    EgressResolverStub.answer("credential-boundary.example.com", [{8, 8, 8, 8}])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Installation, installation)
      Application.put_env(:ixway, ManagedPolicy, policy)
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Enum.each([@topology, @judges], &SettingsCache.delete/1)
      Enum.each([@host, @export, @customer], &SecretsCache.delete/1)
      Registry.reload()
    end)

    :ok
  end

  test "reserved and non-provider secrets cannot become customer outbound headers" do
    for {name, purpose} <- [{@host, "provider"}, {@export, "export"}] do
      trusted_secret(name, purpose, @sentinel)
      document = topology(backend(%{"auth" => %{"type" => "api_key", "secret" => name}}))
      assert {:error, _} = Settings.put(@topology, document)
      assert {:error, _} = Settings.persist(@topology, document, nil, "forged-context")
      refute ManagedPolicy.stored_admissible?(@topology, document)

      resolved = document["backends"] |> hd() |> runtime_backend()
      assert {:error, _} = Backend.resolve_auth(resolved)
    end
  end

  test "unsaved discovery cannot resolve host bytes even before a topology write" do
    trusted_secret(@host, "provider", @sentinel)
    trusted_secret(@export, "export", @sentinel)

    for source <- [{:secret, @host}, {:secret, @export}, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}] do
      runtime =
        Backend.from_config!(%{
          id: "unsaved-probe",
          provider: :anthropic,
          auth: {:api_key, source}
        })

      assert {:error, _} = Backend.resolve_auth(runtime)
      assert {:ok, %{outcome: :failed}} = ModelDiscovery.discover(runtime)
    end
  end

  test "an unchanged host auth cannot be carried to another backend destination" do
    host = host_backend(%{auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}}})
    assert {:ok, _} = Settings.put(@topology, topology(host))

    for changed <- [
          Map.put(host, "base_url", "https://credential-boundary.example.com"),
          Map.put(host, "provider", "openai"),
          Map.put(host, "provider_options", %{"anthropic_version" => "2023-06-01"})
        ] do
      assert {:error, _} = Settings.put(@topology, topology(changed))
      refute ManagedPolicy.stored_admissible?(@topology, topology(changed))
    end
  end

  test "credential pools and host environment options retain their whole backend binding" do
    for overrides <- [
          %{
            auth: :none,
            credentials: [
              %{
                id: "host-pool",
                auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}},
                enabled: true,
                models: ["claude-sonnet-4-5"],
                weight: 1
              }
            ]
          },
          %{
            auth: :none,
            provider_options: [anthropic_version: {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}]
          }
        ] do
      host = host_backend(overrides)
      assert {:ok, _} = Settings.put(@topology, topology(host))
      changed = Map.put(host, "base_url", "https://credential-boundary.example.com")
      assert {:error, _} = Settings.put(@topology, topology(changed))
      refute ManagedPolicy.stored_admissible?(@topology, topology(changed))
    end
  end

  test "judges cannot name host secrets or retain host credentials while retargeting" do
    for {name, purpose} <- [{@host, "provider"}, {@export, "export"}] do
      trusted_secret(name, purpose, @sentinel)

      assert {:error, _} =
               Settings.put(@judges, %{
                 "customer" => judge(%{"credential" => %{"secret" => name}})
               })
    end

    host =
      judge(%{
        "credential" => %{"env" => "SYNTHETIC_HOST_PROVIDER_TOKEN"},
        "base_url" => "https://host.example.invalid"
      })

    Application.put_env(:ixway, ManagedPolicy, settings: %{@judges => %{"host" => host}})
    assert {:ok, _} = Settings.put(@judges, %{"host" => host})
    changed = Map.put(host, "base_url", "https://credential-boundary.example.com")
    assert {:error, _} = Settings.put(@judges, %{"host" => changed})
    refute ManagedPolicy.stored_admissible?(@judges, %{"host" => changed})
  end

  test "mixed legacy environment maps cannot pass static stored-document admission" do
    document =
      topology(
        backend(%{
          "auth" => %{
            "type" => "api_key",
            "secret" => @customer,
            "env" => "SYNTHETIC_HOST_PROVIDER_TOKEN"
          }
        })
      )

    refute ManagedPolicy.stored_admissible?(@topology, document)

    assert {:error, _} =
             document["backends"] |> hd() |> runtime_backend() |> Backend.resolve_auth()

    document =
      topology(
        backend(%{
          "provider_options" => %{
            "anthropic_version" => %{"$env" => "SYNTHETIC_HOST_PROVIDER_TOKEN", "extra" => true}
          }
        })
      )

    refute ManagedPolicy.stored_admissible?(@topology, document)

    # No judge vendor is assumed, so a judge that omits its credential has
    # none; it never inherits a host environment variable.
    assert {:ok, %{"credential" => nil}} =
             JudgeConfig.profile(Map.delete(judge(%{}), "credential"))

    profile = judge(%{"credential" => %{"env" => "JEV_API_KEY"}})
    refute ManagedPolicy.stored_admissible?(@judges, %{"legacy" => profile})

    assert {:error, :credential_unavailable} =
             JudgeClient.evaluate(profile, %{}, %{})
  end

  test "a cached purpose change cannot substitute host bytes for a customer credential" do
    trusted_secret(@customer, "provider", @sentinel)
    runtime = runtime_backend(backend())
    assert {:headers, [{"x-api-key", @sentinel}]} = Backend.resolve_auth(runtime)
    trusted_secret(@customer, "export", "synthetic-export-only")
    assert {:error, _} = Backend.resolve_auth(runtime)
    refute ManagedPolicy.stored_admissible?(@topology, topology(backend()))
  end

  test "standalone and unchanged trusted host backend resolution remain supported" do
    trusted_secret(@host, "export", @sentinel)
    host = host_backend(%{auth: {:api_key, {:secret, @host}}})
    assert {:ok, _} = Settings.put(@topology, topology(host))
    assert {:headers, [{"x-api-key", @sentinel}]} = Backend.resolve_auth(runtime_backend(host))

    Application.put_env(:ixway, Ixway.Installation, mode: :standalone)

    assert {:headers, [{"x-api-key", @sentinel}]} =
             Backend.resolve_auth(
               runtime_backend(backend(%{"auth" => %{"type" => "api_key", "secret" => @host}}))
             )
  end

  test "a copied trusted backend loses host auth and options when any field changes" do
    System.put_env("SYNTHETIC_HOST_PROVIDER_TOKEN", @sentinel)
    on_exit(fn -> System.delete_env("SYNTHETIC_HOST_PROVIDER_TOKEN") end)

    for overrides <- [
          %{auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}}},
          %{auth: :provider},
          %{
            auth: :none,
            provider_options: [anthropic_version: {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}]
          },
          %{
            auth: :none,
            credentials: [
              %{
                id: "pool",
                auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}},
                enabled: true,
                models: ["claude-sonnet-4-5"],
                weight: 1
              }
            ]
          }
        ] do
      host = host_backend(overrides) |> runtime_backend()
      changed = %{host | base_url: "https://credential-boundary.example.com"}

      if host.provider_options == [] do
        assert Backend.resolve_auth(host, "claude-sonnet-4-5") in [
                 :provider,
                 {:headers, [{"x-api-key", @sentinel}]}
               ]

        assert {:error, _} = Backend.resolve_auth(changed, "claude-sonnet-4-5")
      else
        assert {:ok, [anthropic_version: @sentinel]} = Backend.resolve_provider_options(host)
        assert {:error, _} = Backend.resolve_provider_options(changed)
      end
    end
  end

  test "neither JSON nor a runtime map can supply its own trusted binding" do
    host = host_backend(%{auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}}})
    binding = runtime_backend(host).credential_binding
    assert is_binary(binding)

    forged =
      host
      |> Map.put("base_url", "https://credential-boundary.example.com")
      |> Map.put("credential_binding", binding)

    parsed = runtime_backend(forged)
    assert parsed.credential_binding == nil
    assert {:error, _} = Backend.resolve_auth(parsed)

    runtime =
      forged
      |> GatewayConfig.runtime_backend!()
      |> Map.put(:credential_binding, binding)
      |> Backend.from_config!()

    assert runtime.credential_binding == nil
    assert {:error, _} = Backend.resolve_auth(runtime)
  end

  test "unchanged trusted host imports keep their complete credential binding" do
    host = host_backend(%{auth: {:api_key, {:env, "SYNTHETIC_HOST_PROVIDER_TOKEN"}}})
    document = topology(host)

    assert {admitted, []} =
             ManagedPolicy.Gateway.admit(document, GatewayConfig.configured_document())

    assert {:ok, _} = Settings.put(@topology, admitted)

    changed = topology(Map.put(host, "base_url", "https://credential-boundary.example.com"))

    assert {admitted, [_ | _]} =
             ManagedPolicy.Gateway.admit(changed, GatewayConfig.configured_document())

    assert hd(admitted["backends"]) == host
    assert {:ok, _} = Settings.put(@topology, admitted)
  end

  test "provider authentication files and native CLI selectors are host-only" do
    for options <- [
          %{"oauth_file" => "/synthetic/auth.json"},
          %{"auth_file" => "/synthetic/auth.json"},
          %{"auth_mode" => "oauth"},
          %{"service_account_json" => "/synthetic/service-account.json"},
          %{"github_copilot_auth" => "gh"},
          %{"github_copilot_auth" => "auto"}
        ] do
      document = topology(backend(%{"auth" => "none", "provider_options" => options}))
      assert {:error, _} = Settings.put(@topology, document)
      refute ManagedPolicy.stored_admissible?(@topology, document)

      assert {:error, _} =
               document["backends"]
               |> hd()
               |> runtime_backend()
               |> Backend.resolve_provider_options()
    end
  end

  test "native adapters receive explicit credentials even when the declared auth is none" do
    for provider <- [:google_vertex, :openai_codex] do
      backend = Backend.from_config!(%{id: "native-boundary", provider: provider, auth: :none})
      assert {:headers, []} = Backend.resolve_auth(backend)
      options = EgressReqLLM.credential_options(backend, :api_key, "unused")
      assert options[:access_token] == "unused"
      refute Keyword.has_key?(options, :api_key)

      assert EgressReqLLM.credential_options(backend, :api_key, @sentinel)[:access_token] ==
               @sentinel

      if provider == :openai_codex do
        assert {:ok, %{token: "unused", source: :option}} = ReqLLM.Auth.resolve(provider, options)
      else
        assert {:ok, model} = ReqLLM.model(%{provider: provider, id: "gemini-2.5-flash"})
        assert {:ok, adapter} = ReqLLM.provider(provider)

        assert {:ok, request} =
                 adapter.attach_stream(
                   model,
                   ReqLLM.Context.new([ReqLLM.Context.user("synthetic credential boundary")]),
                   options ++ [project_id: "synthetic-project", region: "global"],
                   Ixway.Finch
                 )

        headers =
          Enum.map(request.headers, fn {name, value} -> {String.downcase(name), value} end)

        assert {"authorization", "Bearer unused"} in headers
      end
    end
  end

  test "blank credentials fail before native adapters can select ambient authentication" do
    trusted_secret(@customer, "provider", "")

    body = %{
      "model" => "synthetic-model",
      "messages" => [%{"role" => "user", "content" => "synthetic boundary"}],
      "max_tokens" => 1
    }

    conn = Plug.Test.conn(:post, "/v1/messages")

    for provider <- [:google_vertex, :openai_codex],
        {auth, headers} <- [
          {:client_passthrough, [{"x-api-key", ""}]},
          {:client_passthrough, [{"authorization", "Bearer "}]},
          {:client_passthrough, [{"x-api-key", "  "}]},
          {{:api_key, {:secret, @customer}}, []},
          {{:bearer, "  "}, []}
        ] do
      backend = Backend.from_config!(%{id: "blank-boundary", provider: provider, auth: auth})

      request = %Request{
        method: "POST",
        url: "https://credential-boundary.example.com",
        headers: headers,
        body: Jason.encode!(body),
        backend: backend,
        parsed_body: body,
        ingress_dialect: :anthropic,
        target_model: body["model"]
      }

      assert {:error, ^conn, {:missing_credential, "blank-boundary", :blank_credential}} =
               EgressReqLLM.execute(request, conn)
    end
  end

  test "new customer credentials commit with both provider and judge configuration" do
    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "atomic-boundary",
                 "provider" => "anthropic",
                 "models" => "claude-sonnet-4-5",
                 "auth" => "new_secret",
                 "credential_name" => @customer,
                 "credential" => @sentinel
               },
               nil
             )

    assert {:ok, @sentinel} = Secrets.fetch_provider(@customer)
    assert {:ok, backend} = Registry.backend("atomic-boundary")
    assert {:headers, [{"x-api-key", @sentinel}]} = Backend.resolve_auth(backend)

    params =
      SystemOneProfiles.draft(%{"provider" => "typesafe"}, SystemOneProfiles.defaults())
      |> Map.merge(%{
        "name" => "atomic-boundary-judge",
        "credential_value" => @sentinel
      })

    assert {:ok, profiles} = SystemOneProfiles.save(params, nil)
    reference = profiles["atomic-boundary-judge"]["credential"]["secret"]
    on_exit(fn -> SecretsCache.delete(reference) end)
    assert {:ok, @sentinel} = Secrets.fetch_provider(reference)
  end

  test "provider resolution stays in ETS and atomic purpose changes never return other bytes" do
    trusted_secret(@customer, "provider", @sentinel)
    runtime = runtime_backend(backend())
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :repo, :query],
        fn _, _, _, _ -> send(owner, :unexpected_sql) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    for _ <- 1..10,
        do: assert({:headers, [{"x-api-key", @sentinel}]} = Backend.resolve_auth(runtime))

    refute_receive :unexpected_sql
    :telemetry.detach(handler)

    provider =
      struct!(
        Secret,
        Map.merge(Secrets.encrypt(@customer, "provider", @sentinel), %{
          name: @customer,
          purpose: "provider"
        })
      )

    export =
      struct!(
        Secret,
        Map.merge(Secrets.encrypt(@customer, "export", "synthetic-export-only"), %{
          name: @customer,
          purpose: "export"
        })
      )

    writer =
      Task.async(fn ->
        for _ <- 1..100,
            do:
              (
                SecretsCache.put(export)
                SecretsCache.put(provider)
              )
      end)

    for _ <- 1..1000 do
      assert Secrets.fetch_provider(@customer) in [:error, {:ok, @sentinel}]
    end

    Task.await(writer)
  end

  test "unclassified and undecryptable cache entries cannot be used as provider credentials" do
    trusted_secret(@customer, "provider", @sentinel)

    :sys.replace_state(SecretsCache, fn state ->
      :ets.insert(SecretsCache.table(), {@customer, "synthetic-legacy-entry"})
      state
    end)

    assert {:ok, "synthetic-legacy-entry"} = Secrets.fetch(@customer)
    assert :error = Secrets.fetch_provider(@customer)

    invalid =
      struct!(
        Secret,
        Map.merge(Secrets.encrypt(@customer, "provider", @sentinel), %{
          name: @customer,
          purpose: "export"
        })
      )

    SecretsCache.put(invalid)
    assert :error = Secrets.fetch_provider(@customer)
    assert :error = Secrets.fetch_provider("absent-provider-credential")
  end

  defp backend(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "customer-boundary",
        "provider" => "anthropic",
        "base_url" => "https://credential-boundary.example.com",
        "auth" => %{"type" => "api_key", "secret" => @customer},
        "models" => ["claude-sonnet-4-5"]
      },
      overrides
    )
  end

  defp topology(backend), do: %{"backends" => [backend], "intents" => []}

  defp runtime_backend(backend),
    do: backend |> GatewayConfig.runtime_backend!() |> Backend.from_config!()

  defp host_backend(overrides) do
    configured =
      Map.merge(
        %{
          id: "host-boundary",
          provider: :anthropic,
          base_url: "https://host.example.invalid",
          auth: :none,
          models: ["claude-sonnet-4-5"]
        },
        overrides
      )

    Application.put_env(:ixway, Ixway.Gateway, backends: [configured], aliases: [], baseline: nil)
    GatewayConfig.configured_document()["backends"] |> hd()
  end

  defp judge(overrides) do
    Map.merge(
      %{
        "provider" => "endpoint",
        "model" => "synthetic-judge",
        "base_url" => "https://credential-boundary.example.com",
        "residency" => "cloud",
        "credential" => nil
      },
      overrides
    )
  end

  defp trusted_secret(name, purpose, plaintext) do
    fields = Map.merge(Secrets.encrypt(name, purpose, plaintext), %{name: name, purpose: purpose})
    row = struct!(Secret, fields)

    Repo.insert!(row,
      on_conflict: {:replace, Map.keys(fields) -- [:name]},
      conflict_target: :name
    )

    Secrets.publish(row)
  end
end
