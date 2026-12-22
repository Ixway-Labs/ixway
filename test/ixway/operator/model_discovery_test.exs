defmodule Ixway.Operator.ModelDiscoveryTest do
  # Discovery uses real sockets and bounded worker tasks. Keep its happy-path
  # assertions independent of the compute-heavy asynchronous suites.
  use ExUnit.Case, async: false
  alias Ixway.Gateway.Backend
  alias Ixway.LocalInference.DeploymentFacts
  alias Ixway.Operator.ModelDiscovery

  @card_model "deepseek-ai/deepseek-v4.1-flash"

  test "exact NVIDIA catalogue descriptions retain provider identity and revision" do
    row = ModelDiscovery.catalogue_suggestion(:nvidia, @card_model)
    assert row.model_card["evidence_ref"] == "llmdb:nvidia:" <> @card_model
    assert row.model_card["description"] != ""
    assert String.starts_with?(row.model_card["revision"], "sha256:")
    refute Map.has_key?(row, :class)

    refute Map.has_key?(
             ModelDiscovery.catalogue_suggestion(:anthropic, @card_model),
             :model_card
           )

    refute Map.has_key?(
             ModelDiscovery.catalogue_suggestion(:nvidia, "publisher/not-in-the-catalogue"),
             :model_card
           )
  end

  test "Codex exact model IDs inherit technical catalogue defaults without inventing features" do
    backend = %Backend{id: "codex-defaults", provider: :openai_codex}
    suggestion = ModelDiscovery.suggestion(backend, "gpt-6.1-sol")
    assert suggestion.source == "Bundled OpenAI catalogue"
    assert Enum.sort(suggestion.capabilities) == ~w(completion thinking tools vision)
    refute Map.has_key?(suggestion, :class)

    assert %{source: "Unknown", capabilities: []} =
             ModelDiscovery.suggestion(backend, "gpt-not-a-known-model")
  end

  test "legacy provider origins get defaults but compatible third-party endpoints do not" do
    backend = %Backend{id: "legacy", dialect: :anthropic, base_url: "https://api.anthropic.com"}

    assert %{source: "Bundled catalogue", capabilities: caps} =
             ModelDiscovery.suggestion(backend, "claude-sonnet-5")

    assert "tools" in caps

    assert %{source: "Unknown", capabilities: []} =
             ModelDiscovery.suggestion(
               %{backend | base_url: "https://other.example"},
               "claude-sonnet-5"
             )
  end

  defmodule Provider do
    use Plug.Router
    plug :match
    plug Plug.Parsers, parsers: [:json], json_decoder: Jason
    plug :dispatch

    get "/api/tags" do
      send(conn.private.test_pid, {:ollama_discovery_headers, conn.req_headers})
      json(conn, %{models: [%{name: "custom-local", digest: String.duplicate("a", 64)}]})
    end

    post "/api/show" do
      json(conn, %{
        capabilities: ["tools", "vision", "completion"],
        template: "fixture template",
        details: %{quantization_level: "Q4_K_M"}
      })
    end

    get "/api/version" do
      json(conn, %{version: "fixture-engine"})
    end

    get "/v1/models" do
      send(
        conn.private.test_pid,
        {:discovery_auth, get_req_header(conn, "x-api-key"),
         get_req_header(conn, "anthropic-version")}
      )

      if conn.query_string == "limit=100" do
        json(conn, %{
          data: [
            %{
              id: "custom-cloud",
              capabilities: %{vision: %{supported: true}, thinking: %{supported: false}}
            }
          ],
          has_more: true,
          last_id: "custom-cloud"
        })
      else
        json(conn, %{data: [%{id: "custom-next"}], has_more: false})
      end
    end

    get "/redirect/v1/models" do
      conn |> put_resp_header("location", "/v1/models") |> send_resp(302, "")
    end

    get "/cards/v1/models" do
      send(conn.private.test_pid, :card_model_list_read)

      json(conn, %{
        data: [
          %{
            id: "deepseek-ai/deepseek-v4.1-flash",
            capabilities: %{vision: %{supported: false}},
            description: "Unreviewed endpoint prose does not replace the catalogue card.",
            doc_url: "http://127.0.0.1/private"
          }
        ]
      })
    end

    get "/failure/:status/v1/models" do
      send_resp(conn, String.to_integer(status), "sensitive upstream detail")
    end

    get "/oversize/v1/models" do
      json(conn, %{data: [], padding: String.duplicate("x", 1_048_576)})
    end

    get "/partial/v1/models" do
      json(conn, %{
        data: [nil, %{id: ""}, %{id: "local-snapshot", capabilities: %{unknown: true}}]
      })
    end

    get "/old/api/tags" do
      json(conn, %{models: [%{name: "legacy"}]})
    end

    post "/old/api/show" do
      send_resp(conn, 404, "")
    end

    get "/malformed/v1/models" do
      json(conn, [%{unexpected: true}])
    end

    get "/unauthorized/v1/models" do
      send_resp(conn, 401, ~s({"error":"invalid x-api-key"}))
    end

    match _ do
      send(conn.private.test_pid, {:unexpected_discovery_path, conn.request_path})
      conn |> send_resp(404, "no metadata")
    end

    defp json(conn, body),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  test "an incomplete list is usable for display but never for background synchronization", %{
    url: url
  } do
    backend = %Backend{id: "partial", engine: :vllm, base_url: url <> "/partial", auth: :none}

    assert {:ok, %{partial: true, models: [%{id: "local-snapshot", source: "Unknown"}]}} =
             ModelDiscovery.discover(backend)

    assert {:error, :model_discovery_unavailable} = ModelDiscovery.discover_ids(backend)

    legacy = %{backend | engine: :ollama, base_url: url <> "/old"}

    assert {:ok, %{models: [%{id: "legacy", source: "Unknown"}]}} =
             ModelDiscovery.discover(legacy)
  end

  test "unsupported connections never forward a credential to a guessed path", %{url: url} do
    backend = %Backend{id: "unsupported", auth: {:bearer, "private-probe"}, base_url: url}

    for candidate <- [
          %{backend | engine: :bedrock},
          %{backend | transport_provider: :openai},
          %{backend | codex_account_id: Ecto.UUID.generate()}
        ] do
      assert {:ok, %{outcome: :not_verified, warning: message}} =
               ModelDiscovery.discover(candidate)

      assert is_binary(message)
      assert {:error, :model_discovery_unavailable} = ModelDiscovery.discover_ids(candidate)
    end

    for candidate <- [
          %{backend | engine: :local, transport_provider: :openai},
          %{backend | engine: :vllm, dialect: :openai_chat}
        ] do
      assert {:ok, facts} = ModelDiscovery.deployment_facts(candidate, "local")
      assert facts == DeploymentFacts.unknown()
    end

    refute_received {:discovery_auth, _, _}
    refute_received {:unexpected_discovery_path, _}
  end

  test "a bounded response failure gives the operator a reason without forwarding the body", %{
    url: url
  } do
    for {path, expected} <- [
          {"/failure/200", "not with a model list"},
          {"/failure/429", "rate limiting"},
          {"/failure/503", "error (503)"},
          {"/failure/418", "Unexpected response (418)"},
          {"/oversize", "larger than 1 MB"}
        ] do
      backend = %Backend{
        id: "failing",
        provider: :openai,
        engine: :cloud,
        base_url: url <> path,
        auth: {:bearer, "sensitive request"}
      }

      assert {:ok, %{outcome: :failed, warning: warning}} = ModelDiscovery.discover(backend)
      assert warning =~ expected
      refute warning =~ "sensitive"
    end
  end

  test "serving inspection requests metadata only and preserves unknowns", %{url: url} do
    backend = %Backend{
      id: "identity-fixture",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: url <> "/v1",
      auth: :none,
      models: ["custom-local"]
    }

    assert {:ok, facts} = ModelDiscovery.deployment_facts(backend, "custom-local")
    assert facts["artifact"]["value"] == String.duplicate("a", 64)
    assert facts["engine_version"]["value"] == "fixture-engine"
    assert facts["engine_build"]["value"] == nil
    refute_receive {:unexpected_discovery_path, _}

    assert {:error, :deployment_observation_unavailable} =
             ModelDiscovery.deployment_facts(%{backend | location: :cloud}, "custom-local")
  end

  test "provider feature overrides preserve catalogue card provenance without fetching pages", %{
    url: url
  } do
    expected = ModelDiscovery.catalogue_suggestion(:nvidia, @card_model).model_card

    backend = %Backend{
      id: "cards",
      provider: :nvidia,
      dialect: :openai_chat,
      engine: :cloud,
      base_url: url <> "/cards/v1",
      auth: :none,
      models: [@card_model]
    }

    assert {:ok, %{models: [model]}} = ModelDiscovery.discover(backend)
    assert model.model_card == expected
    refute "vision" in model.capabilities
    assert model.source == "Provider API + catalogue"
    assert_receive :card_model_list_read
    refute_receive {:unexpected_discovery_path, _}
    refute_receive :card_model_list_read
  end

  test "Ollama discovery sends the configured header without silently repairing it", %{url: url} do
    for {kind, expected} <- [
          {:api_key, {"x-api-key", "synthetic-key"}},
          {:bearer, {"authorization", "Bearer synthetic-key"}}
        ] do
      backend = %Backend{
        id: "ollama-cloud",
        provider: :ollama,
        engine: :cloud,
        base_url: url,
        auth: {kind, "synthetic-key"},
        models: ["test-model"]
      }

      assert {:ok, _} = ModelDiscovery.discover(backend)
      assert_receive {:ollama_discovery_headers, headers}
      assert expected in headers
    end
  end

  setup do
    owner = self()
    plug = fn conn, opts -> Provider.call(Plug.Conn.put_private(conn, :test_pid, owner), opts) end
    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}"}
  end

  test "Ollama artifact metadata is proposed without declaring a quality or mutating routing", %{
    url: url
  } do
    backend = %Backend{
      id: "discovery-local",
      engine: :ollama,
      base_url: url <> "/v1",
      auth: :none,
      models: ["probe-model"]
    }

    assert {:ok,
            %{
              models: [%{id: "custom-local", capabilities: capabilities, source: "Provider API"}],
              outcome: :discovered,
              warning: nil
            }} = ModelDiscovery.discover(backend)

    assert Enum.sort(capabilities) == ~w(completion tools vision)
  end

  test "Anthropic model pages use the configured credential and explicit capability flags", %{
    url: url
  } do
    backend = %Backend{
      id: "discovery-cloud",
      provider: :anthropic,
      engine: :cloud,
      base_url: url,
      auth: {:api_key, "test-discovery-key"},
      models: ["probe-model"]
    }

    assert {:ok, %{models: [first, second], partial: false}} = ModelDiscovery.discover(backend)
    assert %{id: "custom-cloud", capabilities: ["vision"], source: "Provider API"} = first
    assert %{id: "custom-next", source: "Unknown"} = second
    assert_receive {:discovery_auth, ["test-discovery-key"], ["2023-06-01"]}
  end

  test "redirects and malformed metadata fall back without following a credential-bearing request",
       %{url: url} do
    for suffix <- ["/redirect", "/malformed"] do
      backend = %Backend{
        id: "bad-metadata",
        provider: :anthropic,
        engine: :cloud,
        base_url: url <> suffix,
        auth: {:api_key, "test-private-value"},
        models: ["unknown-test-model"]
      }

      assert {:ok, %{warning: warning, outcome: :failed} = result} =
               ModelDiscovery.discover(backend)

      assert warning =~
               if(suffix == "/redirect", do: "redirected (302)", else: "not with a model list")

      refute inspect(result) =~ "test-private-value"
      refute_receive {:discovery_auth, _, _}
    end
  end

  describe "a failed discovery names its cause" do
    test "a rejected key reads as a rejected key, with its status", %{url: url} do
      backend = %Backend{
        id: "rejected",
        provider: :anthropic,
        engine: :cloud,
        base_url: url <> "/unauthorized",
        auth: {:api_key, "test-rejected-value"},
        models: ["claude-sonnet-4-20250514"]
      }

      assert {:ok, %{outcome: :failed, warning: warning} = result} =
               ModelDiscovery.discover(backend)

      assert warning =~ "The provider rejected the API key (401)."
      refute inspect(result) =~ "test-rejected-value"
    end

    test "a wrong path names the URL it asked and the 404", %{url: url} do
      backend = %Backend{
        id: "wrong-path",
        provider: :openai,
        engine: :cloud,
        base_url: url <> "/nowhere",
        auth: {:api_key, "test-wrong-path"},
        models: ["gpt-4o"]
      }

      assert {:ok, %{outcome: :failed, warning: warning}} = ModelDiscovery.discover(backend)
      assert warning =~ "No model list at #{url}/nowhere/v1/models (404)."
    end

    test "a closed port on an Ollama host is connection refused, with no suggestions promised" do
      url = closed_url()

      backend = %Backend{
        id: "dead-ollama",
        engine: :ollama,
        base_url: url,
        auth: :none,
        models: []
      }

      assert {:ok, %{outcome: :failed, warning: warning, models: []}} =
               ModelDiscovery.discover(backend)

      assert warning =~ "Nothing answered at #{url}/api/tags (connection refused)."
      assert warning =~ "host.docker.internal"
      assert warning =~ "Compose service name"
      refute warning =~ "suggestion"
    end

    test "credentials embedded in the endpoint URL never reach the message", %{url: url} do
      "http://" <> host = url

      backend = %Backend{
        id: "userinfo",
        dialect: :openai_chat,
        engine: :local,
        base_url: "http://operator:test-userinfo-value@" <> host <> "/nowhere",
        auth: :none,
        models: ["local-model"]
      }

      assert {:ok, %{outcome: :failed, warning: warning}} = ModelDiscovery.discover(backend)
      assert warning =~ "(404)"
      refute warning =~ "test-userinfo-value"
    end
  end

  defp closed_url do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    "http://127.0.0.1:#{port}"
  end

  test "catalogue suggestions name their source and never imply account access" do
    backend = %Backend{
      id: "catalogue",
      provider: :openai,
      engine: :cloud,
      auth: :client_passthrough,
      models: ["gpt-4o"]
    }

    assert %{source: "Bundled catalogue", capabilities: caps} =
             ModelDiscovery.suggestion(backend, "gpt-4o")

    assert "tools" in caps
    assert "vision" in caps
    assert {:ok, %{warning: warning, outcome: :not_verified}} = ModelDiscovery.discover(backend)
    assert warning =~ "nothing to verify"
    assert warning =~ "bundled catalogue"
    assert warning =~ "not checked"
  end

  # ADR-0170. Which ids a Codex account may use is the account's policy; what
  # one of those ids can do is the OpenAI row's, since Codex serves OpenAI's
  # ids and llm_db carries no `openai_codex` catalogue.
  test "a managed Codex connection's suggestions read the OpenAI row for the same id" do
    backend = %Backend{
      id: "codex",
      provider: :openai_codex,
      engine: :cloud,
      codex_account_id: "acct",
      models: ["gpt-6-luna"]
    }

    assert %{source: "Bundled OpenAI catalogue", capabilities: caps} =
             ModelDiscovery.suggestion(backend, "gpt-6-luna")

    assert "tools" in caps
    assert "thinking" in caps

    assert %{source: "Unknown", capabilities: []} =
             ModelDiscovery.suggestion(backend, "gpt-6-luna-canary")

    # The list stays account-scoped: the policy's one id, described, with no
    # "showing N models from the bundled catalogue" promise.
    assert {:ok, %{outcome: :not_verified, warning: warning, models: [row]}} =
             ModelDiscovery.discover(backend)

    assert %{id: "gpt-6-luna", source: "Bundled OpenAI catalogue"} = row
    assert warning =~ "Codex account"
    refute warning =~ "bundled catalogue"
  end

  test "a connection with no bundled catalogue promises no suggestions" do
    backend = %Backend{
      id: "passthrough-custom",
      dialect: :openai_chat,
      engine: :local,
      base_url: "http://127.0.0.1:1",
      auth: :client_passthrough,
      models: []
    }

    assert {:ok, %{warning: warning, outcome: :not_verified, models: []}} =
             ModelDiscovery.discover(backend)

    assert warning =~ "nothing to verify"
    refute warning =~ "catalogue"
  end
end
