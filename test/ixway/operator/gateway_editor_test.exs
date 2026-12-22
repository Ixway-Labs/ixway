defmodule Ixway.Operator.GatewayEditorTest do
  use ExUnit.Case, async: true

  alias Ixway.Operator.{GatewayConfig, GatewayEditor, ModelDiscovery}

  @catalog_model "nvidia/nemotron-3.5-lightning-30b-a3b"
  @manual_card %{
    "description" => "Reviewed model description for this deployment.",
    "evidence_ref" => "operator:qualification-2026-10-26",
    "revision" => "operator-v1"
  }

  test "backend import snapshots exact catalog model descriptions without assigning a quality class" do
    params = %{
      "id" => "nvidia-import",
      "provider" => "nvidia",
      "engine" => "cloud",
      "models" => @catalog_model <> ", missing-model",
      "auth" => "client_passthrough"
    }

    assert {:ok, document} = GatewayEditor.add_backend(%{}, params)
    assert document["declared_capabilities"] == []
    assert [entry] = document["model_cards"]
    assert entry["model"] == @catalog_model

    assert entry["card"] ==
             ModelDiscovery.suggestion(%{provider: :nvidia}, @catalog_model).model_card

    assert {:ok, edited} =
             GatewayEditor.save_backend(document, %{
               "id" => "nvidia-import",
               "original_id" => "nvidia-import"
             })

    assert edited["declared_capabilities"] == []
    assert edited["model_cards"] == document["model_cards"]
  end

  test "model and bulk edits preserve explicit cards and removal until explicitly replaced" do
    document = %{
      "backends" => [
        %{
          "id" => "nvidia-import",
          "provider" => "nvidia",
          "models" => [],
          "auth" => "client_passthrough"
        }
      ]
    }

    params = %{"backend" => "nvidia-import", "model" => @catalog_model, "class" => "standard"}

    assert {:ok, imported} = GatewayEditor.save_model(document, params)
    assert hd(imported["model_cards"])["card"]["description"] != ""

    assert {:ok, custom} =
             GatewayEditor.save_model(imported, Map.put(params, "model_card", @manual_card))

    assert {:ok, edited} =
             GatewayEditor.save_models(custom, [Map.put(params, "capabilities", [])])

    assert hd(edited["model_cards"])["card"] == @manual_card
    assert hd(edited["declared_capabilities"])["capabilities"] == []

    assert {:ok, removed} = GatewayEditor.save_model(edited, Map.put(params, "model_card", nil))
    assert {:ok, retained} = GatewayEditor.save_model(removed, params)
    entry = hd(retained["model_cards"])
    assert Map.has_key?(entry, "card")
    assert entry["card"] == nil

    assert {:ok, restored} =
             GatewayEditor.save_model(retained, Map.put(params, "model_card", @manual_card))

    assert hd(restored["model_cards"])["card"] == @manual_card
  end

  test "backend edits retain model-specific overrides and do not duplicate declarations" do
    document = %{
      "backends" => [
        %{
          "id" => "nvidia-import",
          "provider" => "nvidia",
          "models" => [@catalog_model],
          "auth" => "client_passthrough"
        }
      ],
      "declared_capabilities" => [
        %{
          "backend" => "nvidia-import",
          "model" => @catalog_model,
          "class" => "frontier",
          "capabilities" => []
        }
      ],
      "model_cards" => [
        %{"backend" => "nvidia-import", "model" => @catalog_model, "card" => @manual_card}
      ]
    }

    assert {:ok, edited} =
             GatewayEditor.save_backend(document, %{
               "id" => "nvidia-import",
               "original_id" => "nvidia-import",
               "class" => "standard"
             })

    assert [descriptor] = edited["declared_capabilities"]
    assert hd(edited["model_cards"])["card"] == @manual_card
    assert descriptor["class"] == "standard"
    assert descriptor["capabilities"] == []
  end

  test "card-only import refuses a concurrently written card and never changes capabilities" do
    backend = %{
      "id" => "nvidia-import",
      "provider" => "nvidia",
      "models" => [@catalog_model],
      "auth" => "client_passthrough"
    }

    document = %{"backends" => [backend], "declared_capabilities" => []}
    params = %{"backend" => "nvidia-import", "model" => @catalog_model}
    assert {:ok, imported} = GatewayEditor.import_model_card(document, params)
    assert imported["declared_capabilities"] == []
    assert hd(imported["backends"])["models"] == backend["models"]

    concurrent =
      Map.put(document, "model_cards", [
        %{"backend" => "nvidia-import", "model" => @catalog_model, "card" => @manual_card}
      ])

    assert {:error, reason} = GatewayEditor.import_model_card(concurrent, params)
    assert reason =~ "already has a card"

    assert {:error, _} =
             GatewayEditor.import_model_card(document, Map.put(params, "model", "not-served"))
  end

  test "deleting a backend removes only its card inventory" do
    document = %{
      "backends" => [
        %{"id" => "one", "provider" => "nvidia", "models" => [], "auth" => "client_passthrough"},
        %{"id" => "two", "provider" => "nvidia", "models" => [], "auth" => "client_passthrough"}
      ],
      "model_cards" => [
        %{"backend" => "one", "model" => @catalog_model, "card" => @manual_card},
        %{"backend" => "two", "model" => @catalog_model, "card" => nil}
      ]
    }

    assert {:ok, removed} = GatewayEditor.delete_backend(document, "one")
    assert [%{"backend" => "two", "card" => nil}] = removed["model_cards"]
  end

  test "invalid explicit model cards reject the complete bulk proposal" do
    document = %{
      "backends" => [
        %{
          "id" => "nvidia-import",
          "provider" => "nvidia",
          "models" => [],
          "auth" => "client_passthrough"
        }
      ]
    }

    params = %{"backend" => "nvidia-import", "model" => @catalog_model}
    invalid = Map.put(@manual_card, "description", String.duplicate("x", 2_001))

    assert {:error, _} =
             GatewayEditor.save_models(document, [params, Map.put(params, "model_card", invalid)])
  end

  test "subscription form edits preserve allowance ownership and public pool metadata" do
    subscription = %{
      "quota" => "required",
      "owner_id" => "shared-owner",
      "pool_id" => "independent",
      "subscription_type" => "coding",
      "plan" => "standard",
      "label" => "Coding Standard"
    }

    backend = %{
      "id" => "subscription",
      "provider" => "openai",
      "models" => ["gpt-test"],
      "auth" => %{"type" => "bearer", "env" => "SYNTHETIC_SUBSCRIPTION_KEY"},
      "subscription" => subscription
    }

    document = %{"backends" => [backend]}

    params = %{
      "id" => "subscription",
      "original_id" => "subscription",
      "subscription_quota" => "required",
      "subscription_paused" => "true"
    }

    assert {:ok, updated} = GatewayEditor.save_backend(document, params)
    saved = hd(updated["backends"])["subscription"]

    assert Map.take(saved, ~w(owner_id pool_id subscription_type plan label)) ==
             Map.drop(subscription, ["quota"])

    assert saved["paused"] == true

    assert {:ok, disabled} =
             GatewayEditor.save_backend(updated, %{params | "subscription_quota" => ""})

    assert hd(disabled["backends"])["subscription"] == nil
  end

  test "quality-only declarations start with standard capabilities and preserve explicit overrides" do
    params = %{
      "id" => "codex-defaults",
      "provider" => "openai_codex",
      "engine" => "cloud",
      "models" => "gpt-6.1-sol",
      "auth" => "client_passthrough",
      "class" => "standard"
    }

    assert {:ok, document} = GatewayEditor.add_backend(%{}, params)

    assert Enum.sort(hd(document["declared_capabilities"])["capabilities"]) ==
             ~w(completion thinking tools vision)

    row = %{"backend" => "codex-defaults", "model" => "gpt-6.1-sol", "class" => "frontier"}
    assert {:ok, document} = GatewayEditor.save_model(document, Map.put(row, "capabilities", []))
    assert {:ok, document} = GatewayEditor.save_model(document, row)
    assert hd(document["declared_capabilities"])["capabilities"] == []

    fresh = Map.put(document, "declared_capabilities", [])
    assert {:ok, document} = GatewayEditor.save_model(fresh, row)
    assert "tools" in hd(document["declared_capabilities"])["capabilities"]
  end

  test "adding a connection preserves unrelated topology and refuses duplicate IDs" do
    document = %{
      "backends" => [
        %{
          "id" => "existing",
          "provider" => "anthropic",
          "models" => ["model-one"],
          "auth" => "client_passthrough"
        }
      ],
      "aliases" => [
        %{"name" => "stable", "targets" => [%{"backend" => "existing", "model" => "model-one"}]}
      ],
      "catalog_defaults" => %{"anthropic" => "stable"}
    }

    assert {:ok, original} = GatewayConfig.validate(document)

    params = %{
      "id" => "new",
      "provider" => "openai",
      "engine" => "cloud",
      "models" => "model-two, model-three",
      "auth" => "client_passthrough"
    }

    assert {:ok, updated} = GatewayEditor.add_backend(original, params)
    assert Map.delete(updated, "backends") == Map.delete(original, "backends")
    assert hd(updated["backends"]) == hd(original["backends"])
    assert List.last(updated["backends"])["models"] == ["model-two", "model-three"]
    assert {:error, _reason} = GatewayEditor.add_backend(updated, params)
  end

  test "credential references and provider choices are validated before any write" do
    params = %{
      "id" => "new",
      "provider" => "unknown",
      "engine" => "cloud",
      "models" => "model",
      "auth" => "provider"
    }

    assert {:error, _reason} = GatewayEditor.add_backend(%{}, params)

    assert {:error, "Choose a named provider credential."} =
             GatewayEditor.add_backend(%{}, %{params | "auth" => "secret"})
  end

  test "fleet identity edits preserve untouched telemetry, model profiles and credentials" do
    document = %{
      "backends" => [
        %{
          "id" => "local",
          "engine" => "ollama",
          "dialect" => "openai_chat",
          "base_url" => "http://localhost:11434",
          "auth" => %{"type" => "bearer", "env" => "LOCAL_ENGINE_KEY"},
          "models" => ["local-model"],
          "max_parallel" => 2,
          "telemetry" => %{
            "enabled" => true,
            "adapter" => "ollama",
            "interval_ms" => 1_000,
            "stale_ms" => 5_000,
            "timeout_ms" => 2_000
          },
          "model_profiles" => %{"local-model" => %{"context_tokens" => 8_192, "decode_tps" => 40}}
        }
      ]
    }

    assert {:ok, document} = GatewayConfig.validate(document)
    [before] = document["backends"]

    params = %{
      "original_id" => "local",
      "id" => "local",
      "provider" => "",
      "engine" => "ollama",
      "dialect" => "openai_chat",
      "base_url" => "http://localhost:11434",
      "auth" => "keep",
      "models" => "local-model",
      "location" => "local",
      "resource_group" => "gpu-0",
      "replica_group" => "same-artifact",
      "deployment_revision" => "rev-2"
    }

    assert {:ok, updated} = GatewayEditor.save_backend(document, params)
    [after_edit] = updated["backends"]
    assert after_edit["auth"] == before["auth"]
    assert after_edit["telemetry"] == before["telemetry"]
    assert after_edit["model_profiles"] == before["model_profiles"]
    assert after_edit["max_parallel"] == 2
    assert after_edit["resource_group"] == "gpu-0"
    assert after_edit["replica_group"] == "same-artifact"
    assert after_edit["deployment_revision"] == "rev-2"
  end

  test "a lifecycle edit retains routes and credentials and rejects unknown states" do
    params = %{
      "id" => "local",
      "engine" => "ollama",
      "dialect" => "openai_chat",
      "base_url" => "http://localhost:11434",
      "auth" => "none",
      "models" => "local-model"
    }

    assert {:ok, document} = GatewayEditor.add_backend(%{}, params)

    document =
      Map.put(document, "aliases", [
        %{
          "name" => "local-alias",
          "targets" => [%{"backend" => "local", "model" => "local-model"}]
        }
      ])

    assert {:ok, drained} = GatewayEditor.backend_lifecycle(document, {"local", "draining"})
    assert hd(drained["backends"])["lifecycle"] == "draining"
    assert {:ok, canonical} = GatewayConfig.validate(document)
    assert drained["aliases"] == canonical["aliases"]
    assert hd(drained["backends"])["auth"] == hd(document["backends"])["auth"]
    assert {:ok, resumed} = GatewayEditor.backend_lifecycle(drained, {"local", "ready"})
    assert hd(resumed["backends"])["lifecycle"] == "ready"
    assert {:error, _} = GatewayEditor.backend_lifecycle(resumed, {"local", "destroyed"})
    assert {:error, _} = GatewayEditor.backend_lifecycle(resumed, {"gone", "draining"})
  end

  test "partial telemetry edits preserve origin and timing while blank facts remove only themselves" do
    backend = %{
      "id" => "partial",
      "engine" => "ollama",
      "dialect" => "openai_chat",
      "base_url" => "http://localhost:11434",
      "auth" => "none",
      "models" => ["m"],
      "telemetry" => %{
        "enabled" => true,
        "adapter" => "ollama",
        "url" => "http://localhost:11434/api/ps",
        "interval_ms" => 2000,
        "stale_ms" => 10_000
      },
      "cost_model" => %{"idle_watts" => 10, "peak_watts" => 100, "capital_usd" => 2000},
      "model_profiles" => %{"m" => %{"revision" => "weights", "decode_tps" => 10}}
    }

    assert {:ok, document} = GatewayConfig.validate(%{"backends" => [backend]})

    assert {:ok, edited} =
             GatewayEditor.save_backend(document, %{
               "original_id" => "partial",
               "id" => "partial",
               "telemetry_enabled" => false,
               "hardware_cost" => true,
               "capital_usd" => "2100"
             })

    [after_edit] = edited["backends"]
    assert after_edit["telemetry"]["url"] == backend["telemetry"]["url"]
    assert after_edit["telemetry"]["interval_ms"] == 2000
    refute after_edit["telemetry"]["enabled"]
    assert after_edit["cost_model"]["peak_watts"] == 100
    assert after_edit["cost_model"]["capital_usd"] == 2100

    assert {:ok, cleared} =
             GatewayEditor.save_model_profile(edited, %{
               "backend" => "partial",
               "model" => "m",
               "revision" => ""
             })

    assert hd(cleared["backends"])["model_profiles"]["m"] == %{"decode_tps" => 10}
  end

  test "OpenAI connection credentials use bearer authorization" do
    params = %{
      "id" => "openai",
      "provider" => "openai",
      "engine" => "cloud",
      "models" => "gpt-6-luna",
      "auth" => "secret",
      "secret" => "provider.openai"
    }

    assert {:ok, %{"backends" => [%{"auth" => auth}]}} =
             GatewayEditor.add_backend(%{}, params)

    assert auth == %{"type" => "bearer", "secret" => "provider.openai"}
  end

  test "deleting an unreferenced connection clears its declarations but preserves other routes" do
    document = %{
      "backends" => [
        %{
          "id" => "primary",
          "dialect" => "openai_chat",
          "base_url" => "http://localhost:11434",
          "auth" => "none",
          "models" => ["model-one"]
        },
        %{
          "id" => "duplicate",
          "dialect" => "anthropic",
          "base_url" => "http://localhost:11434",
          "auth" => "none",
          "models" => ["model-one"]
        }
      ],
      "aliases" => [
        %{"name" => "stable", "targets" => [%{"backend" => "primary", "model" => "model-one"}]}
      ],
      "declared_capabilities" => [
        %{
          "backend" => "duplicate",
          "model" => "model-one",
          "class" => "light",
          "capabilities" => []
        }
      ]
    }

    assert {:ok, original} = GatewayConfig.validate(document)
    assert {:ok, updated} = GatewayEditor.delete_backend(original, "duplicate")
    assert Enum.map(updated["backends"], & &1["id"]) == ["primary"]
    assert updated["aliases"] == original["aliases"]
    assert updated["declared_capabilities"] == []
    assert {:error, reason} = GatewayEditor.delete_backend(updated, "duplicate")
    assert reason =~ "no longer exists"
  end

  test "deleting a connection used by a route explains what must be edited" do
    document = %{
      "backends" => [
        %{
          "id" => "primary",
          "dialect" => "openai_chat",
          "base_url" => "http://localhost:11434",
          "auth" => "none",
          "models" => ["model-one"]
        }
      ],
      "aliases" => [
        %{"name" => "stable", "targets" => [%{"backend" => "primary", "model" => "model-one"}]}
      ]
    }

    assert {:ok, original} = GatewayConfig.validate(document)
    assert {:error, reason} = GatewayEditor.delete_backend(original, "primary")
    assert reason =~ "stable"
    assert reason =~ "Remove it from those routing profiles"
  end

  describe "a refused routing profile names each model and why" do
    @document %{
      "backends" => [
        %{"id" => "passthrough", "engine" => "cloud", "auth" => "client_passthrough"},
        %{"id" => "undeclared", "engine" => "cloud", "auth" => "none"},
        %{"id" => "weak", "engine" => "ollama", "auth" => "none"},
        %{"id" => "cloudy", "engine" => "cloud", "auth" => "none"},
        %{"id" => "fine", "engine" => "ollama", "auth" => "none"}
      ],
      "declared_capabilities" => [
        %{"backend" => "passthrough", "model" => "p-model", "class" => "frontier"},
        %{"backend" => "weak", "model" => "w-model", "class" => "light"},
        %{"backend" => "cloudy", "model" => "c-model", "class" => "frontier"},
        %{"backend" => "fine", "model" => "f-model", "class" => "frontier"}
      ]
    }

    defp profile(targets) do
      %{
        "profile" => %{
          "name" => "ixway/checked",
          "capability" => "frontier",
          "residency" => "local_only",
          "strategy" => %{"module" => "Ixway.Gateway.Routing.Declared", "opts" => %{}},
          "mode" => "shadow",
          "targets" => Enum.map(targets, fn [backend, model] -> target(backend, model) end)
        }
      }
    end

    defp target(backend, model), do: %{"backend" => backend, "model" => model}

    test "every failing target is named with the condition it failed" do
      assert {:error, reason} =
               GatewayEditor.put_profile(
                 @document,
                 profile([
                   ["passthrough", "p-model"],
                   ["undeclared", "u-model"],
                   ["weak", "w-model"],
                   ["cloudy", "c-model"],
                   ["fine", "f-model"],
                   ["gone", "g-model"]
                 ])
               )

      assert reason =~
               "passthrough / p-model: its connection forwards the client's own credential"

      assert reason =~ "undeclared / u-model: no quality class is declared for it"
      assert reason =~ "weak / w-model: declared Light, below this profile's Frontier minimum"
      assert reason =~ "cloudy / c-model: execution location is not declared local"
      assert reason =~ "gone / g-model: its connection no longer exists"
      refute reason =~ "fine / f-model"
    end

    test "one failing condition names only that one" do
      assert {:error, reason} =
               GatewayEditor.put_profile(@document, profile([["weak", "w-model"]]))

      assert reason =~ "weak / w-model: declared Light"
      refute reason =~ "local engine"
      refute reason =~ "credential"
    end
  end
end
