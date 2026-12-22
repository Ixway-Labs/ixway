defmodule Ixway.Operator.AskModelOptionsTest do
  @moduledoc """
  Render-time options for `ask.model`'s select control.

  `async: false`: like `Ixway.Gateway.ModelCatalogTest`, this reads the
  node-global gateway registry, which a concurrent test mutating the same
  ETS table would race.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.AskModelOptions

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp seed(backends, declared_capabilities \\ []) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      intents: [],
      catalog_defaults: %{},
      declared_capabilities: declared_capabilities,
      baseline: nil
    )

    :ok = Registry.reload()
  end

  defp backend(id, models) do
    %{
      id: id,
      dialect: :openai_chat,
      engine: :ollama,
      base_url: "http://127.0.0.1:11434",
      auth: :none,
      models: models,
      priority: 10
    }
  end

  describe "resolve/1 with an empty catalogue" do
    test "does not raise and offers only the off option" do
      seed([])

      assert AskModelOptions.resolve(nil) == [{"— off —", ""}]
    end

    test "keeps a stale current value selectable, labeled as such" do
      seed([])

      assert AskModelOptions.resolve("ghost-model") == [
               {"— off —", ""},
               {"ghost-model (not in catalogue)", "ghost-model"}
             ]
    end

    test "treats an empty current value the same as unset" do
      seed([])

      assert AskModelOptions.resolve("") == [{"— off —", ""}]
    end
  end

  describe "resolve/1 with a seeded catalogue" do
    test "labels a discoverable model with its serving backend" do
      seed([backend("ollama-cloud", ["glm-5.2"])])

      assert {"glm-5.2 · ollama-cloud", "glm-5.2"} in AskModelOptions.resolve(nil)
    end

    test "appends tools only when the capability registry has a positive descriptor" do
      seed(
        [backend("ollama-cloud", ["glm-5.2"])],
        [%{backend: "ollama-cloud", model: "glm-5.2", capabilities: [:tools], class: :standard}]
      )

      assert {"glm-5.2 · ollama-cloud · tools", "glm-5.2"} in AskModelOptions.resolve(nil)
    end

    test "an unprobed (unknown) descriptor never asserts tools support" do
      seed([backend("ollama-cloud", ["glm-5.2"])])

      options = AskModelOptions.resolve(nil)
      refute {"glm-5.2 · ollama-cloud · tools", "glm-5.2"} in options
      assert {"glm-5.2 · ollama-cloud", "glm-5.2"} in options
    end

    test "de-duplicates a model served by more than one backend into one labeled option" do
      seed([backend("ollama-a", ["shared-model"]), backend("ollama-b", ["shared-model"])])

      options = AskModelOptions.resolve(nil)
      assert {"shared-model · ollama-a, ollama-b", "shared-model"} in options
      assert Enum.count(options, fn {_label, value} -> value == "shared-model" end) == 1
    end

    test "does not mark a current value stale when the catalogue still serves it" do
      seed([backend("ollama-cloud", ["glm-5.2"])])

      options = AskModelOptions.resolve("glm-5.2")
      refute Enum.any?(options, fn {label, _value} -> label =~ "not in catalogue" end)
    end
  end
end
