defmodule Ixway.Gateway.BackendTest do
  # Pure functions over structs and (uniquely named) env vars — safe async.
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend

  defp backend(overrides) do
    struct!(%Backend{id: "b1", dialect: :anthropic, base_url: "https://example.com"}, overrides)
  end

  # Through `from_config!/1`, so declarations are validated and the served set
  # resolved — `struct!/2` alone skips both.
  defp declared(overrides) do
    %{id: "b1", dialect: :anthropic, base_url: "https://example.com"}
    |> Map.merge(Map.new(overrides))
    |> Backend.from_config!()
  end

  test "basic batches recognize direct providers independently of native adapters" do
    for provider <- [:openai, :anthropic, :google, :xai, :amazon_bedrock, :mistral, :groq] do
      assert Backend.batch_provider?(backend(provider: provider, base_url: nil))
    end

    assert Backend.batch_provider?(
             backend(provider: :amazon_bedrock, engine: :bedrock, base_url: nil)
           )

    assert Backend.batch_provider?(
             backend(provider: :google_vertex, engine: :vertex, base_url: nil)
           )

    for {provider, url, transport, prefix} <- [
          {:groq, "https://api.groq.com/openai", nil, nil},
          {:google, "https://generativelanguage.googleapis.com", :openai, "/v1beta/openai"},
          {:amazon_bedrock, "https://bedrock-runtime.us-east-1.amazonaws.com/openai", :openai,
           nil}
        ] do
      assert Backend.batch_provider?(
               backend(
                 provider: provider,
                 base_url: url,
                 transport_provider: transport,
                 api_prefix: prefix
               )
             )
    end

    for url <- ["https://api.openai.com", "https://api.openai.com/v1/"] do
      assert Backend.batch_provider?(backend(provider: :openai, base_url: url))
    end

    for url <- [
          "https://compatible.example",
          "https://api.openai.com/proxy",
          "https://api.openai.com/?x=1",
          "https://u@api.openai.com",
          "https://api.openai.com/#fragment"
        ] do
      refute Backend.batch_provider?(backend(provider: :openai, base_url: url))
    end

    refute Backend.batch_provider?(backend(provider: :ollama, base_url: nil))
    refute Backend.batch_provider?(backend(provider: :openai, base_url: nil, engine: :local))
  end

  describe "serves?/2" do
    test "a declared id is served and nothing near it is" do
      backend = declared(models: ["gpt-4o", "claude-sonnet-4-5"])

      assert Backend.serves?(backend, "gpt-4o")
      assert Backend.serves?(backend, "claude-sonnet-4-5")
      refute Backend.serves?(backend, "gpt-4o-mini")
      refute Backend.serves?(backend, "claude-sonnet")
    end

    # ADR-0111. A pattern could be routed against but never enumerated, so
    # `/v1/models` and the router disagreed about the same backend.
    test "a model pattern is refused at construction, naming the fix" do
      assert_raise ArgumentError, ~r/model patterns are no longer supported.*claude-\*/s, fn ->
        declared(models: ["claude-*"])
      end

      assert_raise ArgumentError, ~r/ixway\.models\.expand/, fn ->
        declared(models: ["*"])
      end
    end

    test "declaring nothing follows the provider's catalogue" do
      backend = Backend.from_config!(%{id: "openai", provider: :openai, auth: :none})

      assert Backend.serves?(backend, "gpt-4o")
      refute Backend.serves?(backend, "claude-sonnet-4-5")
      assert "gpt-4o" in Backend.served_models(backend)
    end

    # The catalogue is the enumeration; declaring ids narrows it rather than
    # widening it, so a backend cannot claim a model it would then refuse.
    test "declaring ids narrows a provider-backed backend" do
      backend =
        Backend.from_config!(%{
          id: "openai",
          provider: :openai,
          auth: :none,
          models: ["gpt-4o"]
        })

      assert Backend.serves?(backend, "gpt-4o")
      refute Backend.serves?(backend, "gpt-4o-mini")
      assert Backend.served_models(backend) == ["gpt-4o"]
    end

    test "declaring nothing with no catalogue to follow serves nothing" do
      backend =
        Backend.from_config!(%{id: "raw", dialect: :anthropic, base_url: "https://x.test"})

      assert Backend.served_models(backend) == []
      refute Backend.serves?(backend, "anything-at-all")
    end
  end

  # ADR-0170. Describing an id and enumerating ids are different questions:
  # the OpenAI row says what `gpt-6-luna` can hold, but OpenAI's API
  # catalogue does not say which ids a Codex account may use.
  describe "catalogue_providers/1" do
    test "a provider-backed backend is described by its own catalogue" do
      assert Backend.catalogue_providers(backend(provider: :openai)) == [:openai]
      assert Backend.catalogue_providers(backend(provider: :anthropic)) == [:anthropic]
    end

    test "a Codex backend is described by the OpenAI row behind the id it serves" do
      assert Backend.catalogue_providers(backend(provider: :openai_codex)) ==
               [:openai_codex, :openai]
    end

    test "a backend with no logical provider is described by nothing" do
      assert Backend.catalogue_providers(backend(provider: nil)) == []
      assert Backend.catalogue_providers(%{id: "plain", dialect: :openai_chat}) == []
    end

    test "a Codex backend still enumerates no catalogue of its own" do
      # An omitted `models` follows `provider_catalogue/1`, and OpenAI's API
      # catalogue is not a Codex account's entitlement (ADR-0111, ADR-0129).
      assert Backend.provider_catalogue(backend(provider: :openai_codex)) == []

      declared = declared(provider: :openai_codex, dialect: :responses, models: [])
      assert Backend.served_models(declared) == []
      refute Backend.serves?(declared, "gpt-6-luna")
    end
  end

  describe "resolve_auth/1" do
    test ":none resolves to empty headers" do
      assert Backend.resolve_auth(backend(auth: :none)) == {:headers, []}
    end

    test "an api_key sourced from an env var becomes an x-api-key header" do
      var = "IXWAY_TEST_API_KEY_#{System.unique_integer([:positive])}"
      System.put_env(var, "s3cret")
      on_exit(fn -> System.delete_env(var) end)

      assert Backend.resolve_auth(backend(auth: {:api_key, {:env, var}})) ==
               {:headers, [{"x-api-key", "s3cret"}]}
    end

    test "a declaration naming one of Ixway's own variables is refused when the backend is built" do
      for name <- ~w(SECRET_KEY_BASE DATABASE_URL IXWAY_ENCRYPTION_KEYS IXWAY_ADMIN_TOKEN) do
        assert_raise ArgumentError, ~r/Ixway's own settings/, fn ->
          declared(auth: {:bearer, {:env, name}})
        end

        assert_raise ArgumentError, ~r/Ixway's own settings/, fn ->
          declared(
            auth: :none,
            credentials: [%{id: "c1", auth: {:api_key, {:env, name}}}]
          )
        end
      end

      assert %Backend{} = declared(auth: {:bearer, {:env, "OPENAI_API_KEY"}})
    end

    test "provider_options env references are held to the same deny-list, nested or not" do
      for name <- ~w(SECRET_KEY_BASE DATABASE_URL IXWAY_ADMIN_TOKEN release_cookie) do
        for options <- [
              [anthropic_version: {:env, name}],
              [extra: %{"a" => [%{"b" => {:env, name}}]}],
              [headers: [{:x, {:env, name}}]]
            ] do
          assert_raise ArgumentError, ~r/Ixway's own settings/, fn ->
            declared(provider_options: options)
          end
        end
      end

      for name <- ["A=B", "NUL" <> <<0>>] do
        assert_raise ArgumentError, ~r/letters, digits and underscores/, fn ->
          declared(provider_options: [anthropic_version: {:env, name}])
        end
      end

      # Ordinary references, and a keyword *key* named env, still build.
      assert %Backend{} = declared(provider_options: [anthropic_version: {:env, "MY_VERSION"}])
      assert %Backend{} = declared(provider_options: [env: "SECRET_KEY_BASE"])
    end

    test "a missing env var fails with a missing_credential error" do
      var = "IXWAY_TEST_API_KEY_MISSING_#{System.unique_integer([:positive])}"

      assert Backend.resolve_auth(backend(auth: {:api_key, {:env, var}})) ==
               {:error, {:missing_credential, "b1", {:env, var}}}
    end
  end

  describe "from_config!/1" do
    test "malformed declarations stop before the topology is published" do
      for {field, value, error} <- [
            {:label, 3, ~r/label must be a string/},
            {:model_settings, [], ~r/must be an object/},
            {:provider, "openai", ~r/provider must be a ReqLLM provider atom/},
            {:transport_provider, "openai", ~r/transport_provider must be a registered/},
            {:base_url, :missing, ~r/http/},
            {:provider_options, %{}, ~r/must be a keyword list/},
            {:provider_options, ["bad"], ~r/must be a keyword list/},
            {:auth, :implicit, ~r/auth must be/},
            {:credentials, %{}, ~r/credentials must be a list/},
            {:credentials, ["invalid"], ~r/credentials must be maps/}
          ] do
        assert_raise ArgumentError, error, fn -> declared([{field, value}]) end
      end
    end

    test "rejects inconsistent per-model thinking, concurrency and reasoning settings" do
      for settings <- [
            %{thinking: :any},
            %{thinking: :enabled},
            %{thinking: :disabled, thinking_budget: 1},
            %{thinking_budget: 20},
            %{thinking: :enabled, thinking_budget: -1},
            %{max_in_flight: 0},
            %{reasoning_effort: ""},
            %{unknown: true}
          ] do
        assert_raise ArgumentError, ~r/invalid model_settings/, fn ->
          declared(model_settings: %{"local" => settings})
        end
      end
    end

    test "builds a backend and applies defaults" do
      backend =
        Backend.from_config!(%{
          id: "ollama",
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434"
        })

      assert backend.engine == :cloud
      assert backend.auth == :none
      assert backend.models == []
      assert backend.priority == 100
    end

    test "raises on an unknown dialect" do
      assert_raise ArgumentError, ~r/unknown dialect/, fn ->
        Backend.from_config!(%{id: "bad", dialect: :grpc, base_url: "https://example.com"})
      end
    end

    test "raises on a non-http base_url" do
      assert_raise ArgumentError, ~r/base_url/, fn ->
        Backend.from_config!(%{id: "bad", dialect: :anthropic, base_url: "ftp://example.com"})
      end
    end

    test "builds a ReqLLM-only backend from provider identity" do
      backend =
        Backend.from_config!(%{
          id: "gemini",
          provider: :google,
          auth: {:api_key, "test-key"},
          models: ["gemini-2.5-flash"]
        })

      assert backend.provider == :google
      assert backend.dialect == nil
      assert backend.base_url == nil
      assert Backend.req_llm_provider(backend) == {:ok, :google}
    end

    test "infers the ReqLLM provider for legacy dialect backends" do
      anthropic =
        Backend.from_config!(%{
          id: "anthropic",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com"
        })

      openai =
        Backend.from_config!(%{
          id: "openai-compatible",
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434"
        })

      assert Backend.req_llm_provider(anthropic) == {:ok, :anthropic}
      assert Backend.req_llm_provider(openai) == {:ok, :openai}
      assert Backend.logical_provider(anthropic) == nil
      assert Backend.logical_provider(openai) == nil
    end

    test "a custom endpoint can select a transport without assuming its catalogue identity" do
      backend = declared(dialect: :openai_chat, transport_provider: :openai, models: ["custom"])

      assert Backend.req_llm_provider(backend) == {:ok, :openai}
      assert Backend.logical_provider(backend) == nil
      assert Backend.catalogue_providers(backend) == []
      assert Backend.served_models(backend) == ["custom"]
    end

    test "rejects an unknown ReqLLM provider at registry load" do
      assert_raise ArgumentError, ~r/unknown ReqLLM provider/, fn ->
        Backend.from_config!(%{id: "bad", provider: :not_a_req_llm_provider})
      end
    end

    test "accepts every provider registered by this ReqLLM build" do
      providers = ReqLLM.Providers.list()
      assert providers != []

      for provider <- providers do
        backend =
          Backend.from_config!(%{
            id: "provider-#{provider}",
            provider: provider,
            base_url: "https://example.com"
          })

        assert Backend.logical_provider(backend) == provider
        assert Backend.req_llm_provider(backend) == {:ok, provider}
      end
    end

    test "requires either a wire dialect or a ReqLLM provider" do
      assert_raise ArgumentError, ~r/dialect or provider/, fn ->
        Backend.from_config!(%{id: "bad"})
      end
    end
  end

  describe "provider_options" do
    test "nested map and list resolution fails the entire option on a missing reference" do
      var = "IXWAY_OPTION_#{System.unique_integer([:positive])}"
      reference = {:env, var}
      options = [client: [%{region: "west"}, %{headers: [{"x-trace", reference}]}]]
      adapter = declared(provider_options: options)

      assert {:error, {:missing_credential, "b1", ^reference}} =
               Backend.resolve_provider_options(adapter)

      System.put_env(var, "trace")
      on_exit(fn -> System.delete_env(var) end)

      assert {:ok, [client: [%{region: "west"}, %{headers: [{"x-trace", "trace"}]}]]} =
               Backend.resolve_provider_options(adapter)
    end

    test "resolves nested environment references without retaining ambient fallback semantics" do
      var = "IXWAY_VERTEX_TOKEN_#{System.unique_integer([:positive])}"
      System.put_env(var, "vertex-token")
      on_exit(fn -> System.delete_env(var) end)

      backend =
        Backend.from_config!(%{
          id: "vertex",
          provider: :google_vertex,
          auth: :provider,
          models: ["gemini-2.5-flash"],
          provider_options: [
            access_token: {:env, var},
            project_id: "ixway-test",
            region: "us-central1",
            req_http_options: [headers: [{"x-test-token", {:env, var}}]]
          ]
        })

      assert Backend.resolve_auth(backend) == :provider

      assert Backend.resolve_provider_options(backend) ==
               {:ok,
                [
                  access_token: "vertex-token",
                  project_id: "ixway-test",
                  region: "us-central1",
                  req_http_options: [headers: [{"x-test-token", "vertex-token"}]]
                ]}
    end

    test "fails before dialing when an option credential is missing" do
      var = "IXWAY_VERTEX_MISSING_#{System.unique_integer([:positive])}"

      backend =
        Backend.from_config!(%{
          id: "vertex",
          provider: :google_vertex,
          auth: :provider,
          provider_options: [access_token: {:env, var}, project_id: "ixway-test"]
        })

      assert Backend.resolve_provider_options(backend) ==
               {:error, {:missing_credential, "vertex", {:env, var}}}
    end

    test "supports a verified alternate ReqLLM transport without changing logical provider" do
      backend =
        Backend.from_config!(%{
          id: "zai-plan",
          provider: :zai_coding_plan,
          transport_provider: :openai,
          base_url: "https://api.z.ai/api/coding/paas/v4",
          auth: {:api_key, "test-key"}
        })

      assert backend.provider == :zai_coding_plan
      assert Backend.req_llm_provider(backend) == {:ok, :openai}
    end

    test "cannot override gateway-owned retry, timeout, URL, or API-key controls" do
      for key <- [:api_key, :base_url, :receive_timeout, :max_retries] do
        assert_raise ArgumentError, ~r/provider_options.*cannot own/, fn ->
          Backend.from_config!(%{
            id: "bad-options",
            provider: :google,
            provider_options: [{key, "not-owned-here"}]
          })
        end
      end
    end
  end

  describe "from_config!/1 receive_timeout_ms" do
    test "defaults to nil, meaning the global idle guard applies" do
      backend =
        Backend.from_config!(%{id: "b", dialect: :anthropic, base_url: "https://example.com"})

      assert backend.receive_timeout_ms == nil
    end

    test "accepts a positive integer override" do
      backend =
        Backend.from_config!(%{
          id: "slow-local",
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:11434",
          receive_timeout_ms: 1_800_000
        })

      assert backend.receive_timeout_ms == 1_800_000
    end

    test "raises on zero and negative values" do
      for bad <- [0, -600_000] do
        assert_raise ArgumentError, ~r/receive_timeout_ms/, fn ->
          Backend.from_config!(%{
            id: "bad",
            dialect: :anthropic,
            base_url: "https://example.com",
            receive_timeout_ms: bad
          })
        end
      end
    end

    test "raises on a non-integer value" do
      assert_raise ArgumentError, ~r/receive_timeout_ms/, fn ->
        Backend.from_config!(%{
          id: "bad",
          dialect: :anthropic,
          base_url: "https://example.com",
          receive_timeout_ms: "600000"
        })
      end
    end
  end

  describe "weighted credentials" do
    test "auth readiness respects model restrictions, disabled credentials and account custody" do
      missing = {:env, "IXWAY_UNSET_#{System.unique_integer([:positive])}"}

      scoped =
        declared(
          credentials: [
            %{id: "absent", auth: {:api_key, missing}},
            %{id: "off", auth: {:bearer, "fixture"}, enabled: false},
            %{id: "usable", auth: {:bearer, "fixture"}, models: ["pinned"]}
          ]
        )

      assert Backend.auth_configured?(scoped, "pinned")
      refute Backend.auth_configured?(scoped, "other")

      assert {:error, :codex_account_requires_request_scope} =
               Backend.resolve_auth(backend(codex_account_id: "account"))

      assert Backend.trace_context(%{}) == :strip
    end

    test "each credential needs a stable id and explicit, well-formed limits" do
      for {field, value, error} <- [
            {:id, "", ~r/non-empty id/},
            {:enabled, 1, ~r/enabled must be boolean/},
            {:weight, 0, ~r/weight must be positive/},
            {:models, [:unknown], ~r/models must be a list/},
            {:models, ["model-*"], ~r/narrows by model patterns/}
          ] do
        credential = Map.put(%{id: "one", auth: {:bearer, "fixture"}}, field, value)
        assert_raise ArgumentError, error, fn -> declared(credentials: [credential]) end
      end
    end

    test "rotates by weight, honors model scopes, and never selects disabled credentials" do
      first = "IXWAY_CRED_FIRST_#{System.unique_integer([:positive])}"
      second = "IXWAY_CRED_SECOND_#{System.unique_integer([:positive])}"
      disabled = "IXWAY_CRED_DISABLED_#{System.unique_integer([:positive])}"
      System.put_env(first, "first")
      System.put_env(second, "second")
      System.put_env(disabled, "disabled")

      on_exit(fn -> Enum.each([first, second, disabled], &System.delete_env/1) end)

      backend =
        Backend.from_config!(%{
          id: "weighted-#{System.unique_integer([:positive])}",
          dialect: :anthropic,
          base_url: "https://example.com",
          credentials: [
            %{id: "first", auth: {:api_key, {:env, first}}, weight: 1, models: ["claude-sonnet"]},
            %{
              id: "second",
              auth: {:api_key, {:env, second}},
              weight: 3,
              models: ["claude-sonnet"]
            },
            %{
              id: "draining",
              auth: {:api_key, {:env, disabled}},
              weight: 100,
              models: [],
              enabled: false
            }
          ]
        })

      headers = for _ <- 1..40, do: Backend.resolve_auth(backend, "claude-sonnet")

      assert Enum.count(headers, &(&1 == {:headers, [{"x-api-key", "first"}]})) == 10
      assert Enum.count(headers, &(&1 == {:headers, [{"x-api-key", "second"}]})) == 30
      refute Enum.any?(headers, &(inspect(&1) =~ "disabled"))

      assert Backend.resolve_auth(backend, "gpt-5") ==
               {:error, {:missing_credential, backend.id, :no_enabled_credential_for_model}}

      # Drain is a selection-state transition: once disabled, the credential
      # can finish work already dispatched but no new selection can return it.
      drained = %{
        backend
        | credentials:
            Enum.map(backend.credentials, fn credential ->
              if credential.id == "second", do: %{credential | enabled: false}, else: credential
            end)
      }

      assert Enum.all?(1..20, fn _ ->
               Backend.resolve_auth(drained, "claude-sonnet") ==
                 {:headers, [{"x-api-key", "first"}]}
             end)
    end

    test "rejects duplicate ids and invalid credential shapes at registry load time" do
      base = %{
        id: "invalid-credentials",
        dialect: :anthropic,
        base_url: "https://example.com"
      }

      assert_raise ArgumentError, ~r/ids must be unique/, fn ->
        Backend.from_config!(
          Map.put(base, :credentials, [
            %{id: "same", auth: :none},
            %{id: "same", auth: :none}
          ])
        )
      end

      assert_raise ArgumentError, ~r/auth must be/, fn ->
        Backend.from_config!(
          Map.put(base, :credentials, [%{id: "bad", auth: {:cookie, "secret"}}])
        )
      end
    end
  end
end
