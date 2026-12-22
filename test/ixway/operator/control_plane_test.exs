defmodule Ixway.Operator.ControlPlaneTest do
  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Gateway.{Backend, ModelCatalog, Registry}

  alias Ixway.Operator.{
    GatewayConfig,
    Operation,
    Operations,
    Secret,
    Secrets,
    SecretsCache,
    Settings,
    SettingsCache
  }

  setup do
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)

      Enum.each(
        ~w(gateway.topology gateway.admission.max_in_flight inference_debt.downgrade_rules metrics.scrape_token_secret),
        &:ets.delete(SettingsCache.table(), &1)
      )

      Enum.each(~w(metrics-scrape provider-primary), &SecretsCache.delete/1)
      Registry.reload()
    end)

    :ok
  end

  test "pricing refresh exposes an in-process dry run and bounded refusal details" do
    alias Ixway.Pricing.PriceRow
    before_count = Repo.aggregate(PriceRow, :count)
    definition = Enum.find(Operations.definitions(), &(&1.kind == "pricing_seed"))
    assert :dry_run in definition.fields

    assert {:ok, operation} =
             Operations.request("pricing_seed", %{
               "confirmation" => "pricing_seed",
               "dry_run" => "true"
             })

    assert operation.params["dry_run"] == true
    assert :ok = Operations.perform(operation.id)
    result = Repo.get!(Operation, operation.id)
    assert result.status == "succeeded"
    assert result.result["dry_run"] == true
    assert result.result["skipped_count"] >= length(result.result["skipped"])
    assert result.result["loaded_with_count"] >= length(result.result["loaded_with"])
    assert is_list(result.result["loaded_with"])
    assert Repo.aggregate(PriceRow, :count) == before_count
  end

  test "a complete topology validates and hot-swaps atomically" do
    topology = %{
      "backends" => [
        %{
          "id" => "ui-local",
          "dialect" => "openai_chat",
          "engine" => "ollama",
          "base_url" => "http://localhost:11434",
          "auth" => "none",
          "models" => ["qwen3:8b"],
          "priority" => 7
        }
      ],
      "aliases" => [
        %{
          "name" => "claude-ui-default",
          "targets" => [%{"backend" => "ui-local", "model" => "qwen3:8b"}]
        }
      ],
      "catalog_defaults" => %{"anthropic" => "claude-ui-default"}
    }

    assert {:ok, %{source: :store}} = Settings.put("gateway.topology", topology)
    assert {:ok, backend} = Registry.backend("ui-local")
    assert backend.priority == 7
    assert Registry.catalog_defaults() == %{anthropic: "claude-ui-default"}

    broken =
      put_in(topology, ["aliases", Access.at(0), "targets", Access.at(0), "backend"], "missing")

    # The validator's own sentence, not a generic "invalid value": the
    # operator has to know which target of which alias to fix.
    assert {:error, message} = Settings.put("gateway.topology", broken)
    assert is_binary(message)
    assert message =~ "missing"
    assert {:ok, ^backend} = Registry.backend("ui-local")
  end

  # ADR-0111. This topology used to apply and route, while publishing nothing
  # a client could select — the asymmetry the pattern made possible.
  test "a topology carrying a model pattern is refused, and the running one survives" do
    topology = %{
      "backends" => [
        %{
          "id" => "wildcard-passthrough",
          "dialect" => "anthropic",
          "base_url" => "https://api.anthropic.com",
          "auth" => "client_passthrough",
          "models" => ["claude-*"]
        }
      ]
    }

    assert {:error, message} = Settings.put("gateway.topology", topology)
    assert message =~ "wildcard-passthrough"
    assert message =~ "model patterns"
    assert Registry.backend("wildcard-passthrough") == :error
  end

  # A migration that tightens a rule leaves stored documents that were valid
  # when written. Raising through the supervision tree there is the worst of
  # both worlds: the node cannot boot, so the settings UI and every mix task
  # are gone too, and there is no way in to fix the document that is wrong.
  # ADR-0111 shipped that way for an afternoon and took a running gateway down.
  test "a backend that stopped being valid is skipped and named, not fatal" do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(original || [],
        backends: [
          %{
            id: "legacy-pattern",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: ["claude-*"]
          },
          %{
            id: "still-good",
            dialect: :anthropic,
            base_url: "https://api.anthropic.com",
            auth: :client_passthrough,
            models: ["claude-sonnet-4-5"]
          }
        ],
        aliases: [],
        intents: [],
        catalog_defaults: %{},
        baseline: nil
      )
    )

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    # The load survives, and every other backend keeps serving.
    assert Registry.reload() == :ok
    assert Registry.backend("legacy-pattern") == :error
    assert {:ok, good} = Registry.backend("still-good")
    assert Backend.serves?(good, "claude-sonnet-4-5")

    assert [%{id: "legacy-pattern", reason: reason}] = Registry.rejected_backends()
    assert reason =~ "model patterns are no longer supported"

    # And the operator is told, on the surface they would open to fix it.
    warnings = GatewayConfig.catalogue_status().warnings

    assert %{affected_backends: [%{id: "legacy-pattern"}]} =
             Enum.find(warnings, &(&1.code == "backend_not_loaded"))
  end

  test "a backend declaring no models and following no catalogue is named" do
    topology = %{
      "backends" => [
        %{
          "id" => "undeclared-passthrough",
          "dialect" => "anthropic",
          "base_url" => "https://api.anthropic.com",
          "auth" => "client_passthrough",
          "models" => []
        }
      ]
    }

    assert {:ok, %{catalogue: %{discoverable_model_count: 0, warnings: warnings}}} =
             Settings.put("gateway.topology", topology)

    assert Enum.any?(warnings, &(&1.code == "empty_model_catalogue"))

    assert %{affected_backends: [%{id: "undeclared-passthrough"}]} =
             Enum.find(warnings, &(&1.code == "backend_serves_no_models"))

    assert {:ok, backend} = Registry.backend("undeclared-passthrough")
    refute Backend.serves?(backend, "claude-sonnet-4-5")
  end

  # Under ADR-0111 routing and discovery read one set, so the remaining
  # failure is a backend that serves nothing at all: it declared no ids and
  # its provider has no bundled catalogue to follow. `openai_codex` is the
  # live example — the ChatGPT Codex backend publishes no model list.
  test "a backend whose provider has no catalogue and declares nothing is named" do
    topology = %{
      "backends" => [
        %{
          "id" => "codex-subscription",
          "provider" => "openai_codex",
          "dialect" => "responses",
          "base_url" => "https://chatgpt.com/backend-api/codex",
          "upstream_path" => "/responses",
          "auth" => "client_passthrough",
          "models" => []
        },
        %{
          "id" => "anthropic-cloud",
          "provider" => "anthropic",
          "dialect" => "anthropic",
          "base_url" => "https://api.anthropic.com",
          "auth" => "client_passthrough",
          "models" => []
        }
      ]
    }

    assert {:ok, %{catalogue: %{discoverable_model_count: count, warnings: warnings}}} =
             Settings.put("gateway.topology", topology)

    # Anthropic follows llm_db, so the catalogue is not empty overall.
    assert count > 0
    refute Enum.any?(warnings, &(&1.code == "empty_model_catalogue"))

    assert %{affected_backends: [%{id: "codex-subscription"}]} =
             Enum.find(warnings, &(&1.code == "backend_serves_no_models"))

    # Declaring the ids is the fix, and it makes them routable and
    # discoverable in the same act.
    declared =
      put_in(topology, ["backends", Access.at(0), "models"], ["gpt-6-astra", "gpt-5.6-luna"])

    assert {:ok, %{catalogue: %{warnings: warnings}}} =
             Settings.put("gateway.topology", declared)

    refute Enum.any?(warnings, &(&1.code == "backend_serves_no_models"))
    assert {:ok, backend} = Registry.backend("codex-subscription")
    assert Backend.serves?(backend, "gpt-5.6-luna")
    assert "gpt-6-astra" in Map.keys(ModelCatalog.models_by_backend())
  end

  test "encrypted credentials never persist plaintext and resolve through backend auth" do
    sentinel = "provider-sentinel-#{System.unique_integer([:positive])}"

    assert {:ok, secret} =
             Secrets.put(%{name: "provider-primary", purpose: "provider", value: sentinel})

    stored = Repo.get!(Secret, "provider-primary")
    refute stored.ciphertext =~ sentinel
    refute inspect(stored) =~ sentinel
    assert {:ok, ^sentinel} = Secrets.fetch("provider-primary")

    backend =
      Backend.from_config!(%{
        id: "secret-backend",
        dialect: :anthropic,
        base_url: "https://api.anthropic.com",
        auth: {:api_key, {:secret, secret.name}}
      })

    assert {:headers, [{"x-api-key", ^sentinel}]} = Backend.resolve_auth(backend)
  end

  test "operations are allowlisted, confirmation-gated, and single-flight" do
    assert Operations.request("shell", %{}) == {:error, :unknown_operation}
    assert Operations.request("extract", %{}) == {:error, :confirmation_required}

    assert {:ok, first} = Operations.request("audit", %{})
    assert first.status == "queued"

    assert {:error, %Ecto.Changeset{}} = Operations.request("audit", %{})

    assert :ok = Operations.perform(first.id)
    completed = Repo.get!(Operation, first.id)
    assert completed.status == "succeeded"
    assert is_integer(completed.result["count"])

    assert {:ok, second} = Operations.request("audit", %{})
    assert second.id != first.id
  end

  test "reingest refuses an unscoped all-history mutation" do
    params = %{"confirmation" => "reingest", "scope" => "all", "dry_run" => "false"}
    assert Operations.request("reingest", params) == {:error, :invalid_params}
  end

  test "setting reset records an append-only transition and exposes the lower layer" do
    assert {:ok, %{source: :store, value: 321}} =
             Settings.put("retention.raw_capture_days", 321)

    assert {:ok, %{source: :default, value: 30}} =
             Settings.reset("retention.raw_capture_days")

    assert Repo.aggregate(from(c in Ixway.Operator.SettingChange), :count) == 2
  end

  test "JSON-backed setting values retain their runtime types after a cache warm" do
    assert {:ok, %{value: :infinity}} =
             Settings.put("gateway.admission.max_in_flight", :infinity)

    rules = [%{"from_model" => "*", "to_model" => "claude-haiku-4-5"}]
    assert {:ok, %{value: ^rules}} = Settings.put("inference_debt.downgrade_rules", rules)

    :ok = SettingsCache.warm()

    assert Settings.value!("gateway.admission.max_in_flight") == :infinity
    assert Settings.value!("inference_debt.downgrade_rules") == rules
  end

  test "a referenced credential cannot be deleted" do
    assert {:ok, _secret} =
             Secrets.put(%{name: "metrics-scrape", purpose: "export", value: "secret"})

    assert {:ok, _setting} =
             Settings.put("metrics.scrape_token_secret", "metrics-scrape")

    assert Secrets.delete("metrics-scrape") == {:error, :in_use}
  end
end
