defmodule Ixway.Gateway.ModelCatalogTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Backend, Capability, ModelCatalog, Registry}
  alias Ixway.Operator.GatewayConfig

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend("catalog-a", 10), backend("catalog-b", 20)],
      aliases: [
        %{
          name: "z-catalog-single",
          targets: [%{backend: "catalog-a", model: "catalog-model"}]
        },
        %{
          name: "catalog-fallback",
          targets: [
            %{backend: "catalog-a", model: "catalog-model"},
            %{backend: "catalog-b", model: "catalog-model"}
          ]
        }
      ],
      intents: [],
      catalog_defaults: %{responses: "catalog-fallback"},
      declared_capabilities: [
        %{
          backend: "catalog-a",
          model: "catalog-model",
          capabilities: [:tools],
          class: :standard
        },
        %{
          backend: "catalog-b",
          model: "catalog-model",
          capabilities: [],
          class: :standard
        }
      ],
      baseline: nil
    )

    :ok = Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "publishes failover possibility and capability provenance across targets" do
    entries = Map.new(ModelCatalog.entries(), &{&1["id"], &1})
    fallback = entries["catalog-fallback"]

    assert fallback["ixway_resilience"] == %{
             "mid_stream_failover" => false,
             "pre_first_byte_failover_possible" => true
           }

    assert fallback["ixway_capabilities"]["tools"] == %{
             "status" => "partial",
             "provenance" => ["declared"]
           }

    assert fallback["ixway_capabilities"]["vision"] == %{
             "status" => "unsupported",
             "provenance" => ["declared"]
           }

    assert entries["catalog-model"]["ixway_resilience"][
             "pre_first_byte_failover_possible"
           ]
  end

  test "normalizes a stale dialect-only backend before catalogue projection" do
    stale =
      %{
        id: "legacy-stale",
        dialect: :anthropic,
        base_url: "https://api.anthropic.com",
        engine: :cloud,
        auth: :none,
        models: ["legacy-exact-model"],
        priority: 5
      }
      |> Map.put(:__struct__, Backend)

    :ok = Registry.put_backend(stale)

    entry = Enum.find(ModelCatalog.entries(), &(&1["id"] == "legacy-exact-model"))

    assert entry["ixway_provider"] == nil
    assert entry["ixway_transport_provider"] == "anthropic"
    assert entry["ixway_wire_dialect"] == "anthropic"

    assert {:ok, normalized} = Registry.backend("legacy-stale")
    assert Map.has_key?(normalized, :provider)
    assert normalized.provider == nil
  end

  test "keeps an explicit logical provider authoritative" do
    explicit =
      Backend.from_config!(%{
        id: "explicit-google",
        provider: :google,
        base_url: "https://example.com",
        models: ["catalog-explicit-model"]
      })

    :ok = Registry.put_backend(explicit)

    entry = Enum.find(ModelCatalog.entries(), &(&1["id"] == "google:catalog-explicit-model"))

    assert entry["ixway_provider"] == "google"
    assert entry["ixway_transport_provider"] == "google"
    assert entry["ixway_wire_dialect"] == nil
  end

  test "publishes exactly what a backend declares, and a capability alone adds nothing" do
    # Since ADR-0111 a capability descriptor is metadata about a model, not a
    # claim that a backend serves it: publishing "local-verified" here while
    # the router refused it is the asymmetry the change removed.
    local =
      Backend.from_config!(%{
        id: "declared-local",
        dialect: :openai_chat,
        base_url: "http://127.0.0.1:11434",
        models: ["local-declared"],
        priority: 50
      })

    :ok = Registry.put_backend(local)
    Capability.put(local.id, "local-verified", [:tools], :verified)

    ids = Enum.map(ModelCatalog.entries(), & &1["id"])

    assert "local-declared" in ids
    refute "local-verified" in ids
    refute Backend.serves?(local, "local-verified")
  end

  test "orders kinds and ids deterministically and marks only configured defaults" do
    entries = ModelCatalog.entries()
    ids = Enum.map(entries, & &1["id"])

    expected =
      entries
      |> Enum.sort_by(&{kind_rank(&1["ixway_model_kind"]), &1["id"]})
      |> Enum.map(& &1["id"])

    assert ids == Enum.map(ModelCatalog.entries(), & &1["id"])
    assert ids == expected

    fallback = Enum.find(entries, &(&1["id"] == "catalog-fallback"))
    other = Enum.find(entries, &(&1["id"] == "z-catalog-single"))

    assert fallback["ixway_recommended"]
    assert fallback["ixway_default_for"] == ["responses"]
    refute other["ixway_recommended"]
    assert other["ixway_default_for"] == []
  end

  test "default declarations accept only one routing abstraction per ingress dialect" do
    routes = %{"catalog-fallback" => 1}

    assert Registry.validate_catalog_defaults!(%{responses: "catalog-fallback"}, routes) == %{
             responses: "catalog-fallback"
           }

    assert_raise ArgumentError, ~r/must name a configured alias or intent/, fn ->
      Registry.validate_catalog_defaults!(%{responses: "catalog-model"}, routes)
    end

    assert_raise ArgumentError, ~r/needs an ingress dialect/, fn ->
      Registry.validate_catalog_defaults!(%{audio_realtime: "catalog-fallback"}, routes)
    end

    assert_raise ArgumentError, ~r/is ambiguous/, fn ->
      Registry.validate_catalog_defaults!(%{responses: "catalog-fallback"}, %{
        "catalog-fallback" => 2
      })
    end
  end

  test "a new key's catalogue names what it left out, and why" do
    config = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(config, :backends, [
        backend("catalog-a", 10),
        %{
          id: "catalog-own-login",
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :client_passthrough,
          models: ["catalog-own-login-model"],
          priority: 20
        },
        %{
          id: "catalog-no-key",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "https://api.anthropic.com",
          auth: {:api_key, {:env, "IXWAY_CATALOG_ABSENT_KEY_TEST"}},
          models: ["catalog-no-key-model"],
          priority: 30
        }
      ])
    )

    :ok = Registry.reload()

    offered = Enum.map(ModelCatalog.entries_for_new_key("anthropic"), & &1["id"])
    assert "catalog-model" in offered
    refute "catalog-own-login-model" in offered
    refute "catalog-no-key-model" in offered

    assert ModelCatalog.new_key_exclusions() == [
             %{
               backend_id: "catalog-no-key",
               reason: :no_credential,
               models: ["catalog-no-key-model"]
             },
             %{
               backend_id: "catalog-own-login",
               reason: :client_passthrough,
               models: ["catalog-own-login-model"]
             }
           ]
  end

  test "dialect filtering and compatibility share the same catalogue projection" do
    ids = ModelCatalog.entries_for(:responses) |> Enum.map(& &1["id"])

    assert "catalog-fallback" in ids
    assert ModelCatalog.compatible?("catalog-fallback", "responses")
    refute ModelCatalog.compatible?("catalog-fallback", "audio_realtime")
  end

  test "a model pattern is refused rather than silently serving what it cannot publish" do
    document = topology([backend_document("passthrough", ["claude-*"])])

    assert {:error, message} = GatewayConfig.preview(document)
    assert message =~ "model patterns are no longer supported"
    assert message =~ "mix ixway.models.expand"
  end

  test "a provider-less backend that declares nothing warns that discovery is empty" do
    document = topology([backend_document("passthrough", [])])

    assert {:ok, %{catalogue: %{discoverable_model_count: 0, warnings: warnings}}} =
             GatewayConfig.preview(document)

    assert %{code: "empty_model_catalogue"} =
             Enum.find(warnings, &(&1.code == "empty_model_catalogue"))

    assert %{affected_backends: [%{id: "passthrough"}]} =
             Enum.find(warnings, &(&1.code == "backend_serves_no_models"))
  end

  test "an explicit concrete backend model removes the empty catalogue warning" do
    document = topology([backend_document("passthrough", ["claude-3-5-sonnet-latest"])])

    assert {:ok, %{catalogue: status}} = GatewayConfig.preview(document)
    assert status.discoverable_model_count == 1
    refute Enum.any?(status.warnings, &(&1.code == "empty_model_catalogue"))
  end

  test "a concrete alias target removes the warning and appears in the proposed catalogue" do
    document =
      topology(
        [backend_document("passthrough", ["claude-sonnet-4-5"])],
        [
          %{
            "name" => "claude-stable",
            "targets" => [
              %{"backend" => "passthrough", "model" => "claude-sonnet-4-5"}
            ]
          }
        ]
      )

    assert {:ok, %{runtime: runtime, catalogue: status}} = GatewayConfig.preview(document)
    ids = runtime |> ModelCatalog.entries() |> Enum.map(& &1["id"])

    assert "claude-stable" in ids
    assert "claude-sonnet-4-5" in ids
    refute Enum.any?(status.warnings, &(&1.code == "empty_model_catalogue"))
  end

  test "a concrete intent target removes the warning and appears in the proposed catalogue" do
    document =
      topology(
        [backend_document("passthrough", ["claude-sonnet-4-5"])],
        [],
        [
          %{
            "name" => "ixway/general",
            "capability" => "standard",
            "targets" => [
              %{"backend" => "passthrough", "model" => "claude-sonnet-4-5"}
            ]
          }
        ]
      )

    assert {:ok, %{runtime: runtime, catalogue: status}} = GatewayConfig.preview(document)
    ids = runtime |> ModelCatalog.entries() |> Enum.map(& &1["id"])

    assert "ixway/general" in ids
    assert "claude-sonnet-4-5" in ids
    refute Enum.any?(status.warnings, &(&1.code == "empty_model_catalogue"))
  end

  test "a backend declaring no models follows its provider's catalogue" do
    document =
      topology([
        backend_document("anthropic-provider", [])
        |> Map.put("provider", "anthropic")
      ])

    assert {:ok, %{runtime: runtime, catalogue: status}} = GatewayConfig.preview(document)
    ids = runtime |> ModelCatalog.entries() |> Enum.map(& &1["id"])

    assert status.discoverable_model_count > 0
    assert Enum.any?(ids, &String.starts_with?(&1, "anthropic:claude-"))
    refute Enum.any?(ids, &String.contains?(&1, "*"))
    refute Enum.any?(status.warnings, &(&1.code == "empty_model_catalogue"))
  end

  test "missing catalogue defaults warn per enabled ingress dialect and invalid defaults still fail" do
    alias_document =
      topology(
        [backend_document("passthrough", ["claude-sonnet-4-5"])],
        [
          %{
            "name" => "claude-stable",
            "targets" => [
              %{"backend" => "passthrough", "model" => "claude-sonnet-4-5"}
            ]
          }
        ]
      )

    assert {:ok, %{catalogue: %{warnings: warnings}}} = GatewayConfig.preview(alias_document)

    assert warnings
           |> Enum.filter(&(&1.code == "missing_catalog_default"))
           |> Enum.map(& &1.ingress_dialect)
           |> Enum.sort() == ~w(anthropic openai_chat responses)

    with_default = put_in(alias_document, ["catalog_defaults"], %{"anthropic" => "claude-stable"})
    assert {:ok, %{catalogue: %{warnings: warnings}}} = GatewayConfig.preview(with_default)

    assert warnings
           |> Enum.filter(&(&1.code == "missing_catalog_default"))
           |> Enum.map(& &1.ingress_dialect)
           |> Enum.sort() == ~w(openai_chat responses)

    invalid =
      put_in(alias_document, ["catalog_defaults"], %{"anthropic" => "claude-sonnet-4-5"})

    assert {:error, message} = GatewayConfig.preview(invalid)
    assert message =~ "must name a configured alias or intent"
  end

  defp backend(id, priority) do
    %{
      id: id,
      dialect: :anthropic,
      engine: :ollama,
      base_url: "http://127.0.0.1:11434",
      auth: :none,
      models: ["catalog-model"],
      priority: priority
    }
  end

  defp topology(backends, aliases \\ [], intents \\ []) do
    %{
      "backends" => backends,
      "aliases" => aliases,
      "intents" => intents,
      "catalog_defaults" => %{}
    }
  end

  defp backend_document(id, models) do
    %{
      "id" => id,
      "dialect" => "anthropic",
      "base_url" => "https://api.anthropic.com",
      "auth" => "client_passthrough",
      "models" => models
    }
  end

  describe "token limits" do
    test "a provider-backed model publishes llm_db's context window and output cap" do
      entries = limits_entries()

      assert entries["claude-opus-5"]["max_input_tokens"] == 1_000_000
      assert entries["claude-opus-5"]["max_tokens"] == 128_000
    end

    test "a multi-target route publishes the smallest ceiling among its targets" do
      entries = limits_entries()

      # Both targets must have declared limits to exercise the minimum.
      # The updated catalog omits limits for opus-4-1; opus-4-5 still declares
      # 200K/64K against opus-5's 1M/128K.
      assert entries["mixed-route"]["max_input_tokens"] == 200_000
      assert entries["mixed-route"]["max_tokens"] == 64_000
    end

    test "a route with an unknown target does not claim another target's window" do
      entries = limits_entries()

      refute Map.has_key?(entries["partly-unknown-route"], "max_input_tokens")
      refute Map.has_key?(entries["partly-unknown-route"], "max_tokens")
    end

    test "a backend with no provider omits the keys rather than publishing null" do
      # The setup block's backends are `engine: :ollama` with no `provider:`,
      # so nothing can be looked up. A null would claim the limit was checked.
      entry = Map.new(ModelCatalog.entries(), &{&1["id"], &1})["catalog-model"]

      refute Map.has_key?(entry, "max_input_tokens")
      refute Map.has_key?(entry, "max_tokens")
    end
  end

  describe "reasoning effort" do
    test "a provider-backed reasoning model publishes llm_db's effort vocabulary" do
      entries = effort_entries()

      assert entries["gpt-5"]["ixway_reasoning_effort"] == ~w(minimal low medium high)
      assert entries["openai:gpt-5"]["ixway_reasoning_effort"] == ~w(minimal low medium high)
    end

    test "a multi-target route publishes the intersection, least effort first" do
      entries = effort_entries()

      # gpt-5 declares minimal/low/medium/high and gpt-5.1 none/low/medium/high.
      # Only the three in both can be promised, and the order is the
      # vocabulary's own — sorting would read `high, low, medium`.
      assert entries["reasoning-route"]["ixway_reasoning_effort"] == ~w(low medium high)
    end

    test "a route that may pick a non-reasoning target promises no effort at all" do
      entries = effort_entries()

      refute Map.has_key?(entries["mixed-reasoning-route"], "ixway_reasoning_effort")
    end

    test "a token budget is not an effort vocabulary" do
      id = "claude-sonnet-4-5-20250929"
      assert {:ok, model} = LLMDB.model(:anthropic, id)
      assert %{"type" => "budget_tokens", "min" => 1024} in model.extra["reasoning_options"]
      refute Enum.any?(model.extra["reasoning_options"], &match?(%{"type" => "effort"}, &1))

      assert %{"id" => ^id} = entry = Map.fetch!(effort_entries(), id)
      refute Map.has_key?(entry, "ixway_reasoning_effort")
    end

    test "a model whose provider states no reasoning omits the key" do
      entries = effort_entries()

      refute Map.has_key?(entries["gpt-4o"], "ixway_reasoning_effort")
    end

    test "a backend with no logical provider omits the key rather than publishing an empty list" do
      # The setup block's backends are `engine: :ollama` with no `provider:`, so
      # nothing can be looked up. `[]` would claim the vocabulary had been read.
      entry = Map.new(ModelCatalog.entries(), &{&1["id"], &1})["catalog-model"]

      refute Map.has_key?(entry, "ixway_reasoning_effort")
    end
  end

  describe "concrete model release dates" do
    test "publishes a dated underlying model for bare and provider-qualified IDs" do
      entries = release_entries([dated_backend("openai-api", :openai, "gpt-6-sol")])

      assert entries["gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
      assert entries["openai:gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
      assert entries["gpt-6-sol"]["created"] == 0
      assert entries["gpt-6-sol"]["created_at"] == "1970-01-01T00:00:00Z"
    end

    test "uses the OpenAI model date for an exact Codex subscription ID" do
      entries = release_entries([dated_backend("codex", :openai_codex, "gpt-6-luna")])

      assert entries["gpt-6-luna"]["ixway_release_date"] == "2026-09-22"
      assert entries["openai_codex:gpt-6-luna"]["ixway_release_date"] == "2026-09-22"
    end

    test "publishes an agreeing date across every target of a bare ID" do
      entries =
        release_entries([
          dated_backend("first", :openai, "gpt-6-sol"),
          dated_backend("second", :openai, "gpt-6-sol")
        ])

      assert entries["gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
      assert entries["openai:gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
    end

    test "omits a conflicting bare date while retaining each qualified date" do
      entries =
        release_entries([
          dated_backend("openai-api", :openai, "gpt-6-astra"),
          dated_backend("azure-api", :azure, "gpt-6-astra")
        ])

      refute Map.has_key?(entries["gpt-6-astra"], "ixway_release_date")
      assert entries["openai:gpt-6-astra"]["ixway_release_date"] == "2026-09-03"
      assert entries["azure:gpt-6-astra"]["ixway_release_date"] == "2026-09-04"
    end

    test "omits unknown dates, including a mixed known and unknown bare ID" do
      entries =
        release_entries([
          dated_backend("openai-api", :openai, "gpt-6-sol"),
          %{
            id: "local",
            dialect: :responses,
            base_url: "http://localhost:4001",
            models: ["gpt-6-sol", "unknown-model"]
          }
        ])

      refute Map.has_key?(entries["gpt-6-sol"], "ixway_release_date")
      refute Map.has_key?(entries["unknown-model"], "ixway_release_date")
      assert entries["openai:gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
    end

    test "omits dates from intents and aliases even when their target is dated" do
      target = %{backend: "openai-api", model: "gpt-6-sol"}

      config = [
        backends: [dated_backend("openai-api", :openai, "gpt-6-sol")],
        aliases: [%{name: "sol-alias", targets: [target]}],
        intents: [%{name: "ixway/sol", capability: :standard, targets: [target]}]
      ]

      entries = Map.new(ModelCatalog.entries(config), &{&1["id"], &1})

      refute Map.has_key?(entries["sol-alias"], "ixway_release_date")
      refute Map.has_key?(entries["ixway/sol"], "ixway_release_date")
      assert entries["gpt-6-sol"]["ixway_release_date"] == "2026-09-22"
    end
  end

  # ADR-0170. llm_db carries no `openai_codex` catalogue and Codex serves
  # OpenAI's own model ids, so a Codex target is described by the OpenAI row
  # for the same id — the row ReqLLM resolves for `openai_codex:<id>` too.
  # ADR-0129 had made that fallback date-only, and a Lemieux session on a
  # Codex route then planned against a 128k guess because nothing published
  # the window.
  describe "managed Codex metadata" do
    test "a Codex subscription target publishes the OpenAI row's context window and output cap" do
      entries = release_entries([dated_backend("codex", :openai_codex, "gpt-6-luna")])

      for id <- ["gpt-6-luna", "openai_codex:gpt-6-luna"] do
        assert entries[id]["max_input_tokens"] == 1_050_000
        assert entries[id]["max_tokens"] == 128_000
      end
    end

    test "fast modes describe every candidate, including Codex, without guessing unknown targets" do
      entries =
        release_entries([
          dated_backend("codex", :openai_codex, "gpt-6.1-sol"),
          dated_backend("api", :openai, "gpt-6.1-sol")
        ])

      assert entries["gpt-6.1-sol"]["ixway_fast_modes"] == %{
               "fast" => "priority",
               "ultrafast" => "ultrafast"
             }

      assert entries["openai_codex:gpt-6.1-sol"]["ixway_fast_modes"] ==
               entries["gpt-6.1-sol"]["ixway_fast_modes"]

      unknown = release_entries([dated_backend("codex", :openai_codex, "unlisted-model")])
      refute Map.has_key?(unknown["unlisted-model"], "ixway_fast_modes")
    end

    test "aliases publish only shared fast tiers and unknown or unsupported candidates remove them" do
      config = [
        backends: [
          dated_backend("sol", :openai, "gpt-6.1-sol"),
          dated_backend("older", :openai, "gpt-5.6"),
          dated_backend("unknown", :google, "unlisted-model")
        ],
        aliases: [
          %{
            name: "mixed-fast",
            targets: [
              %{backend: "sol", model: "gpt-6.1-sol"},
              %{backend: "older", model: "gpt-5.6"}
            ]
          },
          %{
            name: "unknown-fast",
            targets: [
              %{backend: "sol", model: "gpt-6.1-sol"},
              %{backend: "unknown", model: "unlisted-model"}
            ]
          }
        ],
        intents: [
          %{
            name: "ixway/conditional-fast",
            capability: :standard,
            targets: [
              %{backend: "sol", model: "gpt-6.1-sol"},
              %{backend: "unknown", model: "unlisted-model"}
            ],
            fallbacks: %{capacity: %{backend: "unknown", model: "unlisted-model"}}
          }
        ]
      ]

      entries = Map.new(ModelCatalog.entries(config), &{&1["id"], &1})
      assert entries["mixed-fast"]["ixway_fast_modes"] == %{"fast" => "priority"}
      refute Map.has_key?(entries["unknown-fast"], "ixway_fast_modes")
      refute Map.has_key?(entries["ixway/conditional-fast"], "ixway_fast_modes")
    end

    test "a Codex subscription target publishes the OpenAI row's effort vocabulary" do
      entries = release_entries([dated_backend("codex", :openai_codex, "gpt-6-luna")])

      for id <- ["gpt-6-luna", "openai_codex:gpt-6-luna"] do
        assert entries[id]["ixway_reasoning_effort"] == ~w(none low medium high xhigh max)
      end
    end

    test "a bare id served by an API connection and a Codex account reads one row" do
      entries =
        release_entries([
          dated_backend("openai-api", :openai, "gpt-6-luna"),
          dated_backend("codex", :openai_codex, "gpt-6-luna")
        ])

      # Both targets resolve to the same OpenAI row, so the minimum, the
      # intersection and the agreeing date are all that row's own.
      assert entries["gpt-6-luna"]["max_input_tokens"] == 1_050_000
      assert entries["gpt-6-luna"]["max_tokens"] == 128_000
      assert entries["gpt-6-luna"]["ixway_reasoning_effort"] == ~w(none low medium high xhigh max)
      assert entries["gpt-6-luna"]["ixway_release_date"] == "2026-09-22"
    end

    test "a Codex id the OpenAI catalogue lacks omits every llm_db field rather than publishing null" do
      entries = release_entries([dated_backend("codex", :openai_codex, "gpt-6-luna-canary")])
      entry = entries["gpt-6-luna-canary"]

      assert entry["ixway_provider"] == "openai_codex"
      refute Map.has_key?(entry, "max_input_tokens")
      refute Map.has_key?(entry, "max_tokens")
      refute Map.has_key?(entry, "ixway_reasoning_effort")
      refute Map.has_key?(entry, "ixway_release_date")
    end
  end

  defp release_entries(backends) do
    [backends: backends]
    |> ModelCatalog.entries()
    |> Map.new(&{&1["id"], &1})
  end

  defp dated_backend(id, provider, model) do
    %{id: id, provider: provider, base_url: "https://example.com", auth: :none, models: [model]}
  end

  defp limits_entries do
    config = [
      backends: [
        %{
          id: "anthropic-limits",
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://api.anthropic.com",
          auth: :client_passthrough,
          models: ["claude-opus-5", "claude-opus-4-5-20251101"],
          priority: 10
        },
        %{
          id: "unknown-limits",
          dialect: :openai_chat,
          base_url: "https://example.invalid",
          auth: :client_passthrough,
          models: ["unlisted-model"],
          priority: 20
        }
      ],
      aliases: [
        %{
          name: "mixed-route",
          targets: [
            %{backend: "anthropic-limits", model: "claude-opus-5"},
            %{backend: "anthropic-limits", model: "claude-opus-4-5-20251101"}
          ]
        },
        %{
          name: "partly-unknown-route",
          targets: [
            %{backend: "anthropic-limits", model: "claude-opus-5"},
            %{backend: "unknown-limits", model: "unlisted-model"}
          ]
        }
      ],
      intents: [],
      catalog_defaults: %{},
      declared_capabilities: []
    ]

    Map.new(ModelCatalog.entries(config), &{&1["id"], &1})
  end

  defp effort_entries do
    # These endpoints explicitly serve the fixture IDs after their hosted retirement dates.
    config = [
      backends: [
        %{
          id: "openai-effort",
          provider: :openai,
          dialect: :openai_chat,
          base_url: "https://openai-effort.example.test",
          auth: :client_passthrough,
          models: ["gpt-5", "gpt-5.1", "gpt-4o"],
          priority: 10
        },
        %{
          id: "anthropic-effort",
          provider: :anthropic,
          dialect: :anthropic,
          base_url: "https://anthropic-effort.example.test",
          auth: :client_passthrough,
          models: ["claude-sonnet-4-5-20250929"],
          priority: 20
        }
      ],
      aliases: [
        %{
          name: "reasoning-route",
          targets: [
            %{backend: "openai-effort", model: "gpt-5"},
            %{backend: "openai-effort", model: "gpt-5.1"}
          ]
        },
        %{
          name: "mixed-reasoning-route",
          targets: [
            %{backend: "openai-effort", model: "gpt-5"},
            %{backend: "openai-effort", model: "gpt-4o"}
          ]
        }
      ],
      intents: [],
      catalog_defaults: %{},
      declared_capabilities: []
    ]

    Map.new(ModelCatalog.entries(config), &{&1["id"], &1})
  end

  defp kind_rank("intent"), do: 0
  defp kind_rank("alias"), do: 1
  defp kind_rank("concrete"), do: 2
end
