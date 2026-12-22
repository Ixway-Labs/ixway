defmodule Ixway.Operator.ConnectionsTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Backend, Capability, Keys, Registry}

  alias Ixway.Operator.{
    Connections,
    Secret,
    Secrets,
    SecretsCache,
    Setting,
    Settings,
    SettingsCache
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()

      :ets.tab2list(SecretsCache.table())
      |> Enum.each(fn {name, _} -> SecretsCache.delete(name) end)
    end)

    :ok
  end

  test "card import checks locked inventory and never replaces a concurrent operator card" do
    model = "nvidia/nemotron-3.5-lightning-30b-a3b"

    assert {:ok, document} =
             Connections.add_provider(
               %{
                 "id" => "card-import",
                 "provider" => "nvidia",
                 "models" => model,
                 "auth" => "client_passthrough"
               },
               nil
             )

    assert document["declared_capabilities"] == []
    assert Capability.describe("card-import", model).provenance == :unknown

    row = %{"backend" => "card-import", "model" => model}

    manual = %{
      "description" => "A concurrent operator review.",
      "evidence_ref" => "operator:review",
      "revision" => "review-v1"
    }

    assert {:ok, document} =
             Connections.save_model(
               Map.merge(row, %{
                 "class" => "frontier",
                 "capabilities" => [],
                 "model_card" => manual
               }),
               nil
             )

    before = document["declared_capabilities"]
    assert {:error, reason} = Connections.import_model_card(row, nil)
    assert reason =~ "already has a card"
    persisted = Repo.get!(Setting, "gateway.topology").value["value"]
    assert persisted["declared_capabilities"] == before
    assert hd(persisted["model_cards"])["card"] == manual

    assert {:ok, _} =
             Connections.save_model(
               Map.merge(row, %{"class" => "frontier", "capabilities" => [], "model_card" => nil}),
               nil
             )

    assert {:ok, restored} = Connections.import_model_card(row, nil)
    assert restored["declared_capabilities"] == before
    assert hd(restored["model_cards"])["card"]["evidence_ref"] =~ "llmdb:nvidia:"
    assert Capability.describe("card-import", model).class == :frontier
    assert Capability.describe("card-import", model).capabilities == MapSet.new()
  end

  test "provider credential, profile and scoped key form one usable configuration" do
    params = provider()
    assert {:ok, document} = Connections.add_provider(params, nil)
    [backend] = document["backends"]
    secret_name = backend["auth"]["secret"]
    assert {:ok, "test-provider-credential"} = Secrets.fetch(secret_name)
    refute inspect(Repo.one!(Secret)) =~ "test-provider-credential"
    refute inspect(Repo.one!(Setting)) =~ "test-provider-credential"

    assert {:ok, _} =
             Connections.put_profile(
               %{
                 "profile" => %{
                   "name" => "ixway/standard",
                   "capability" => "standard",
                   "residency" => "any",
                   "strategy" => %{
                     "module" => "Ixway.Gateway.Routing.Live",
                     "opts" => %{"objective" => "latency"}
                   },
                   "mode" => "enforce",
                   "pin" => false,
                   "targets" => [%{"backend" => "new-provider", "model" => "test-model"}]
                 }
               },
               nil
             )

    assert {:ok, %{mode: :enforce}} = Registry.intent("ixway/standard")

    assert {:ok, key, token} =
             Keys.create_key(%{
               name: "scoped-onboarding",
               default_intent: "ixway/standard",
               allowed_intents: ["ixway/standard"]
             })

    assert {:ok, ^key} = Keys.authenticate(token)
    assert key.allowed_intents == ["ixway/standard"]
  end

  test "Ollama credentials can be repaired in place without replacing their encrypted value" do
    params =
      Map.merge(provider(), %{
        "provider" => "ollama",
        "base_url" => "https://ollama.com",
        "dialect" => "openai_chat",
        "auth_scheme" => "api_key",
        "credential_name" => "ollama-production",
        "credential" => "  synthetic-ollama-key  "
      })

    assert {:ok, document} = Connections.add_provider(params, nil)
    [backend] = document["backends"]
    assert backend["auth"] == %{"type" => "api_key", "secret" => "ollama-production"}

    assert {:ok, updated} =
             Connections.add_provider(
               %{
                 "original_id" => "new-provider",
                 "id" => "new-provider",
                 "auth" => "keep",
                 "auth_scheme" => "bearer"
               },
               nil
             )

    assert hd(updated["backends"])["auth"] == %{
             "type" => "bearer",
             "secret" => "ollama-production"
           }

    assert Repo.aggregate(Secret, :count) == 1
    assert {:ok, "synthetic-ollama-key"} = Secrets.fetch("ollama-production")
    assert {:ok, runtime} = Registry.backend("new-provider")

    assert Backend.resolve_auth(runtime) ==
             {:headers, [{"authorization", "Bearer synthetic-ollama-key"}]}
  end

  test "new credential names cannot overwrite existing secrets and malformed keys never persist" do
    params = Map.put(provider(), "credential_name", "shared-provider")
    assert {:ok, _} = Connections.add_provider(params, nil)
    assert {:error, _} = Connections.add_provider(Map.put(params, "id", "second"), nil)
    assert {:ok, "test-provider-credential"} = Secrets.fetch("shared-provider")
    assert length(Settings.value!("gateway.topology")["backends"]) == 1

    for bad <- ["", "Bearer synthetic-key", "synthetic\nkey"] do
      assert {:error, _} =
               Connections.add_provider(
                 Map.merge(provider(), %{"id" => "bad", "credential" => bad}),
                 nil
               )
    end

    assert Repo.aggregate(Secret, :count) == 1
  end

  test "generated credential names fit the secret schema for long backend IDs" do
    params =
      Map.put(provider(), "id", "a-very-long-backend-identifier-for-ollama-cloud-production")

    assert {:ok, document} = Connections.add_provider(params, nil)
    name = hd(document["backends"])["auth"]["secret"]
    assert byte_size(name) <= 64
    assert {:ok, "test-provider-credential"} = Secrets.fetch(name)
  end

  test "new-secret persistence itself refuses a name collision" do
    attrs = %{name: "protected-provider", purpose: "provider", credential: "original-key"}
    assert {:ok, saved} = Secrets.persist_new(attrs, nil, "test")

    assert {:error, changeset} =
             Secrets.persist_new(%{attrs | credential: "replacement-key"}, nil, "test")

    assert errors_on(changeset).name
    assert Repo.get!(Secret, attrs.name) == saved
    assert {:ok, "original-key"} = Secrets.decrypt(saved)
  end

  test "invalid connection or credential never leaves a partial credential or topology" do
    assert {:error, _} =
             Connections.add_provider(%{provider() | "provider" => "not-a-provider"}, nil)

    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 0
    assert {:error, _} = Connections.add_provider(%{provider() | "credential" => ""}, nil)
    assert Repo.aggregate(Secret, :count) == 0
    assert Registry.backends() == []
  end

  test "blank provider credentials identify the field and leave no partial save" do
    for blank <- [nil, "", "   "] do
      assert {:error, {:invalid_field, :credential, message}} =
               Connections.add_provider(Map.put(provider(), "credential", blank), nil)

      assert message =~ "choose No authentication"
      assert Repo.aggregate(Secret, :count) == 0
      assert Repo.aggregate(Setting, :count) == 0
      assert Registry.backends() == []
    end

    assert {:ok, document} =
             Connections.add_provider(
               provider() |> Map.put("auth", "none") |> Map.delete("credential"),
               nil
             )

    assert length(document["backends"]) == 1
    assert hd(document["backends"])["auth"] == "none"
    assert Repo.aggregate(Secret, :count) == 0
    assert Repo.aggregate(Setting, :count) == 1
  end

  test "malformed credential refusal identifies the field without returning its value" do
    for malformed <- ["Bearer must-not-appear", "must-not\nappear"] do
      assert {:error, {:invalid_field, :credential, message}} =
               Connections.add_provider(Map.put(provider(), "credential", malformed), nil)

      assert message =~ "without a Bearer prefix or line breaks"
      refute message =~ malformed
      assert Repo.aggregate(Secret, :count) == 0
      assert Repo.aggregate(Setting, :count) == 0
    end
  end

  test "drain, disable and resume publish while retaining profiles and encrypted credentials" do
    assert {:ok, document} = Connections.add_provider(provider(), nil)
    [before] = document["backends"]

    for state <- ["draining", "disabled", "ready"] do
      assert {:ok, changed} = Connections.change_backend_lifecycle("new-provider", state, nil)
      [backend] = changed["backends"]
      assert backend["lifecycle"] == state
      assert backend["auth"] == before["auth"]
      assert backend["models"] == before["models"]
      assert {:ok, active} = Registry.backend("new-provider")
      assert to_string(active.lifecycle) == state
    end

    assert Repo.aggregate(Secret, :count) == 1
    assert {:error, _} = Connections.change_backend_lifecycle("new-provider", "invalid", nil)
    assert {:ok, %{lifecycle: :ready}} = Registry.backend("new-provider")
  end

  test "a delayed publisher cannot replace newer committed topology" do
    {:ok, document} = Connections.add_provider(provider(), nil)

    newer_document =
      Map.update!(document, "backends", fn [backend] ->
        [backend, Map.put(backend, "id", "second-provider")]
      end)

    {:ok, older} = Settings.persist("gateway.topology", document, nil, "test")
    {:ok, newer} = Settings.persist("gateway.topology", newer_document, nil, "test")
    Settings.publish(newer)
    Settings.publish(older)

    assert Registry.backends() |> Enum.map(& &1.id) |> Enum.sort() == [
             "new-provider",
             "second-provider"
           ]
  end

  test "a drained backend can move resources through a partial structured edit without losing its credential" do
    assert {:ok, document} = Connections.add_provider(provider(), nil)
    [before] = document["backends"]
    assert {:ok, _} = Connections.change_backend_lifecycle("new-provider", "draining", nil)

    assert {:ok, document} =
             Connections.add_provider(
               %{
                 "original_id" => "new-provider",
                 "id" => "new-provider",
                 "auth" => "keep",
                 "resource_group" => "edited-gpu"
               },
               nil
             )

    [updated] = document["backends"]
    assert updated["lifecycle"] == "draining"
    assert updated["resource_group"] == "edited-gpu"
    assert updated["models"] == before["models"]
    assert updated["auth"] == before["auth"]
    assert {:ok, _} = Connections.change_backend_lifecycle("new-provider", "ready", nil)

    assert {:ok, %{lifecycle: :ready, resource_group: "edited-gpu"}} =
             Registry.backend("new-provider")
  end

  test "deployment facts edit independently, preserve other models and refuse invalid calibration atomically" do
    assert {:ok, original} = Connections.add_provider(provider(), nil)

    assert {:ok, _} =
             Connections.save_model_profile(
               %{
                 "backend" => "new-provider",
                 "model" => "test-model",
                 "revision" => "weights-1",
                 "quantization" => "bf16",
                 "context_tokens" => "8192",
                 "prefill_tps" => "150.5",
                 "decode_tps" => "20",
                 "load_ms" => "0",
                 "source_ref" => "bench-run-1"
               },
               nil
             )

    assert {:ok, second} =
             Connections.save_model_profile(
               %{
                 "backend" => "new-provider",
                 "model" => "other-model",
                 "context_tokens" => "4096"
               },
               nil
             )

    assert {:ok, changed} =
             Connections.save_model_profile(
               %{
                 "backend" => "new-provider",
                 "model" => "test-model",
                 "decode_tps" => "25"
               },
               nil
             )

    [backend] = changed["backends"]
    assert backend["auth"] == hd(original["backends"])["auth"]
    assert changed["declared_capabilities"] == original["declared_capabilities"]

    assert backend["model_profiles"]["other-model"] ==
             hd(second["backends"])["model_profiles"]["other-model"]

    assert backend["model_profiles"]["test-model"]["revision"] == "weights-1"
    assert backend["model_profiles"]["test-model"]["decode_tps"] == 25

    assert {:error, _} =
             Connections.save_model_profile(
               %{
                 "backend" => "new-provider",
                 "model" => "test-model",
                 "prefill_tps" => "-1"
               },
               nil
             )

    assert Registry.backend("new-provider") |> elem(1) |> Map.get(:model_profiles) ==
             backend["model_profiles"]
  end

  test "connection editing keeps credentials and advanced fields; bulk declarations roll back together" do
    {:ok, document} = Connections.add_provider(provider(), nil)

    document =
      Map.update!(document, "backends", fn [backend] -> [Map.put(backend, "max_parallel", 7)] end)

    {:ok, _} = Settings.put("gateway.topology", document)
    [before] = document["backends"]

    params =
      provider()
      |> Map.drop(["credential", "class"])
      |> Map.merge(%{
        "original_id" => "new-provider",
        "auth" => "keep",
        "models" => "test-model, second-model"
      })

    assert {:ok, updated} = Connections.add_provider(params, nil)
    [after_edit] = updated["backends"]
    assert after_edit["auth"] == before["auth"]
    assert after_edit["max_parallel"] == 7
    assert Repo.aggregate(Secret, :count) == 1

    model = %{
      "backend" => "new-provider",
      "model" => "second-model",
      "class" => "frontier",
      "capabilities" => ["tools"]
    }

    assert {:error, _} = Connections.save_models([model, %{model | "backend" => "gone"}], nil)

    refute Enum.any?(
             Settings.value!("gateway.topology")["declared_capabilities"],
             &(&1["model"] == "second-model")
           )

    assert {:ok, _} = Connections.save_models([model], nil)
    assert Capability.describe("new-provider", "second-model").class == :frontier
  end

  defp provider do
    %{
      "id" => "new-provider",
      "provider" => "openai",
      "engine" => "cloud",
      "models" => "test-model",
      "class" => "standard",
      "auth" => "new_secret",
      "credential" => "test-provider-credential"
    }
  end
end
