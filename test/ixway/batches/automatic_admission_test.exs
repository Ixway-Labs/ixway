defmodule Ixway.Batches.AutomaticAdmissionTest do
  use Ixway.DataCase, async: false

  alias Ixway.Batches
  alias Ixway.Gateway.{Backend, Capability, Intent, Registry}
  alias Ixway.{Installation, ManagedPolicy}
  alias Ixway.Operator.{Settings, SettingsCache}

  @setting "routing.batches_enabled"

  setup do
    before = Registry.snapshot()

    on_exit(fn ->
      Registry.restore(before)
      Registry.reload()
      SettingsCache.delete(@setting)
      SettingsCache.delete("routing.unknown_model")
    end)

    cloud = %Backend{
      id: "admission-cloud",
      provider: :openai,
      models: ["unclassified", "remote-model"],
      base_url: "https://api.openai.com"
    }

    local = %{
      cloud
      | id: "admission-local",
        models: ["local-model"],
        base_url: "https://other.example"
    }

    Registry.put_backend(cloud)
    Registry.put_backend(local)

    for {name, backend, model} <- [
          {"ixway/remote-default", cloud.id, "remote-model"},
          {"ixway/local-default", local.id, "local-model"}
        ] do
      Registry.put_intent(%Intent{
        name: name,
        capability: :standard,
        targets: [%{backend: backend, model: model}]
      })
    end

    Capability.put(local.id, "local-model", [:completion], :declared, :standard)
    {:ok, _} = Settings.reset(@setting)

    %{
      key: %{
        id: Ecto.UUID.generate(),
        project_id: nil,
        default_intent: nil,
        intent_mapping_patterns: []
      }
    }
  end

  test "automatic batches check the enforced default for a known class and the direct route for an unknown class",
       %{key: key} do
    known = payload("local-model")
    unknown = payload("unclassified")
    refute Batches.accepts_requests?(key, known)
    assert Batches.accepts_requests?(%{key | default_intent: "ixway/remote-default"}, known)

    observe =
      key |> Map.put(:observe_only, true) |> Map.put(:default_intent, "ixway/remote-default")

    refute Batches.accepts_requests?(observe, known)

    local_default = %{key | default_intent: "ixway/local-default"}
    assert Batches.accepts_requests?(local_default, unknown)
    {:ok, _} = Settings.put("routing.unknown_model", "known_only")
    refute Batches.accepts_requests?(local_default, unknown)
  end

  test "explicit managed true or false governs all routes while an unset managed setting remains automatic",
       %{key: key} do
    previous = Application.get_all_env(:ixway) |> Keyword.take([Installation, ManagedPolicy])

    on_exit(fn ->
      for module <- [Installation, ManagedPolicy] do
        case Keyword.fetch(previous, module) do
          {:ok, config} -> Application.put_env(:ixway, module, config)
          :error -> Application.delete_env(:ixway, module)
        end
      end
    end)

    Application.put_env(:ixway, Installation, mode: :managed)
    Application.put_env(:ixway, ManagedPolicy, settings: %{})
    assert Settings.automatic_batches?(Settings.current_resolution(@setting))
    refute Batches.accepts_requests?(key, payload("local-model"))

    for enabled <- [true, false] do
      Application.put_env(:ixway, ManagedPolicy, settings: %{@setting => enabled})
      setting = Settings.current_resolution(@setting)
      refute Settings.automatic_batches?(setting)
      assert Batches.accepts_requests?(key, payload("local-model")) == enabled
      assert Batches.accepts_requests?(key, payload("local-model"), setting) == enabled
    end
  end

  test "a transaction can read current admission mode even before its cache observes a change", %{
    key: key
  } do
    {:ok, _} = Settings.put(@setting, true)
    SettingsCache.delete(@setting)
    request = payload("local-model")
    refute Batches.accepts_requests?(key, request)
    assert Batches.accepts_requests?(key, request, Settings.current_resolution(@setting))
  end

  defp payload(model), do: %{"requests" => [%{"body" => %{"model" => model}}]}
end
