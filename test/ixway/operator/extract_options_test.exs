defmodule Ixway.Operator.ExtractOptionsTest do
  @moduledoc """
  Render-time options for the labeling model and endpoint pickers.

  `async: false`: this reads the node-global gateway registry, which a
  concurrent test reloading it would race.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.ExtractOptions

  @ollama "http://localhost:11434/v1"

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp seed(backends) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      intents: [],
      catalog_defaults: %{},
      declared_capabilities: [],
      baseline: nil
    )

    :ok = Registry.reload()
  end

  defp backend(id, dialect, base_url, models) do
    %{
      id: id,
      dialect: dialect,
      engine: :ollama,
      base_url: base_url,
      auth: :none,
      models: models,
      priority: 10
    }
  end

  describe "models/1" do
    test "an empty catalogue offers nothing, without raising" do
      seed([])

      assert ExtractOptions.models(nil) == []
      assert ExtractOptions.models("anthropic") == []
    end

    test "each model notes the backends that serve it" do
      seed([
        backend("gpu-box", :openai_chat, "http://10.0.0.5:11434", ["qwen3-coder:30b", "shared"]),
        backend("claude", :anthropic, "https://api.anthropic.com", ["claude-haiku-4-5", "shared"])
      ])

      models = ExtractOptions.models("self")

      assert {"qwen3-coder:30b", "qwen3-coder:30b", "gpu-box"} in models
      assert {"shared", "shared", "claude, gpu-box"} in models
      assert Enum.map(models, &elem(&1, 1)) == ["claude-haiku-4-5", "qwen3-coder:30b", "shared"]
    end

    test "a direct backend lists the models its own wire serves first" do
      seed([
        backend("gpu-box", :openai_chat, "http://10.0.0.5:11434", ["a-local"]),
        backend("claude", :anthropic, "https://api.anthropic.com", ["z-claude"])
      ])

      assert Enum.map(ExtractOptions.models("anthropic"), &elem(&1, 1)) == ["z-claude", "a-local"]
      assert Enum.map(ExtractOptions.models("openai"), &elem(&1, 1)) == ["a-local", "z-claude"]
    end
  end

  describe "steered/1" do
    # One curated recommendation per route, shown only when served; other
    # light models next, then undeclared ones with a caution; standard and
    # frontier hidden.
    setup do
      models =
        ~w(claude-haiku-4-5 claude-sonnet-5 claude-opus-5 gpt-5-nano gemma4:31b mystery-1 zz-light)

      Application.put_env(:ixway, Ixway.Gateway,
        backends: [backend("cloud", :anthropic, "https://api.example", models)],
        aliases: [],
        intents: [],
        catalog_defaults: %{},
        declared_capabilities:
          for {model, class} <- [
                {"claude-haiku-4-5", :light},
                {"zz-light", :light},
                {"gpt-5-nano", :light},
                {"claude-sonnet-5", :standard},
                {"claude-opus-5", :frontier}
              ] do
            %{backend: "cloud", model: model, class: class, capabilities: [:completion]}
          end,
        baseline: nil
      )

      :ok = Registry.reload()
      %{models: Enum.map(models, &{&1, nil})}
    end

    test "recommended first in the curated order, then light, then undeclared", %{models: models} do
      options = ExtractOptions.steered(models)

      assert Enum.map(options, &elem(&1, 1)) ==
               ~w(gemma4:31b gpt-5-nano claude-haiku-4-5 zz-light mystery-1)

      notes = Map.new(options, fn {_label, id, note} -> {id, note} end)
      assert notes["gemma4:31b"] =~ "Recommended · Most tested"
      assert notes["gpt-5-nano"] =~ "Recommended"
      refute notes["gpt-5-nano"] =~ "Most tested"
      refute notes["claude-haiku-4-5"] =~ "Recommended"
      assert notes["claude-haiku-4-5"] == "light"
      assert notes["mystery-1"] =~ "size not known"
    end

    test "standard and frontier models are not offered" do
      ids =
        [{"claude-sonnet-5", nil}, {"claude-opus-5", nil}]
        |> ExtractOptions.steered()
        |> Enum.map(&elem(&1, 1))

      assert ids == []
    end

    test "a recommendation is matched exactly, so a near name is not one" do
      refute ExtractOptions.recommended?("claude-haiku-4-5")
      refute ExtractOptions.recommended?("gemma4:31b-instruct")
      assert ExtractOptions.recommended?("gemma4:31b")
      assert ExtractOptions.recommended?("google/gemini-2.5-flash-lite")
    end
  end

  describe "endpoints/0" do
    test "an empty registry still offers local Ollama" do
      seed([])

      assert ExtractOptions.endpoints() == [{@ollama, @ollama, "local Ollama · openai"}]
    end

    test "lists each backend's base in the form its labeling client expects" do
      seed([
        backend("gpu-box", :openai_chat, "http://10.0.0.5:11434/", ["m"]),
        backend("claude", :anthropic, "https://api.anthropic.com", ["c"])
      ])

      endpoints = ExtractOptions.endpoints()

      # OpenAI's client appends /chat/completions, Anthropic's /v1/messages.
      assert {"http://10.0.0.5:11434/v1", "http://10.0.0.5:11434/v1", "gpu-box · openai"} in endpoints

      assert {"https://api.anthropic.com", "https://api.anthropic.com", "claude · anthropic"} in endpoints

      assert List.last(endpoints) == {@ollama, @ollama, "local Ollama · openai"}
    end

    test "a backend already at local Ollama is not listed twice" do
      seed([backend("ollama", :openai_chat, "http://localhost:11434", ["m"])])

      assert ExtractOptions.endpoints() == [{@ollama, @ollama, "ollama · openai"}]
    end

    test "never shows a URL's credentials or query secrets" do
      seed([
        backend("leaky", :openai_chat, "https://user:hunter2@llm.example.com", ["m"]),
        backend("keyed", :anthropic, "https://llm.example.org?key=sk-secret", ["c"])
      ])

      rendered = inspect(ExtractOptions.endpoints())

      refute rendered =~ "hunter2"
      refute rendered =~ "sk-secret"
      refute rendered =~ "example"
    end

    test "a Responses or Codex backend is not offered: no labeling client speaks it" do
      seed([backend("codex", :responses, "https://chatgpt.com/backend-api/codex", ["gpt-5"])])

      assert ExtractOptions.endpoints() == [{@ollama, @ollama, "local Ollama · openai"}]
    end
  end
end
