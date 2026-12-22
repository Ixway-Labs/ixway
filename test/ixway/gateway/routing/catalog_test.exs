defmodule Ixway.Gateway.Routing.CatalogTest do
  @moduledoc """
  The shipped strategies, which of them are experimental, and the option
  schema each one's generated form is drawn from (ADR-0249 decision 3 and
  consequences). The schema is only worth having if it cannot drift from the
  strategy's own `validate_opts/1`, so every schema is checked against it.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.Classifier.Document

  alias Ixway.Gateway.Routing.{
    CacheShadow,
    Capability,
    Catalog,
    Classifier,
    Declared,
    Economic,
    Escalation,
    External,
    Live,
    Pool,
    Stage,
    SystemOne,
    TaskIntent
  }

  alias Ixway.Operator.GatewayConfig

  @all [
    Declared,
    Stage,
    Pool,
    Live,
    Economic,
    Capability,
    CacheShadow,
    External,
    Classifier,
    Escalation,
    SystemOne,
    TaskIntent
  ]

  # Options a form never draws: a test seam and a campaign's own stamp. The
  # editor keeps whatever value the document already holds for them.
  @hidden [:client, :campaign_id]

  test "every shipped strategy is in the catalogue, in the editor's order" do
    assert Catalog.strategies() == @all
    assert Enum.all?(@all, &Catalog.shipped?/1)
    refute Catalog.shipped?(Ixway.Gateway.Registry)
  end

  test "the editor shows the strategies in display order, Declared order last" do
    assert Catalog.display_order() == [
             Stage,
             SystemOne,
             TaskIntent,
             Classifier,
             Capability,
             Economic,
             Live,
             Pool,
             Escalation,
             External,
             CacheShadow,
             Declared
           ]

    assert Enum.sort(Catalog.display_order()) == Enum.sort(Catalog.strategies())
  end

  test "experimental is a property of the catalogue: Classifier, Escalation, System One and Task intent" do
    assert Enum.filter(@all, &Catalog.experimental?/1) ==
             [Classifier, Escalation, SystemOne, TaskIntent]
  end

  test "each strategy names the guide section its card links to" do
    for module <- @all do
      assert %{id: id} = Ixway.Docs.section(Catalog.doc(module)), inspect(module)
      assert id == Catalog.doc(module)
    end
  end

  test "the six request-reading strategies open a guide page of their own" do
    for {module, slug} <- [
          {Stage, "routing-strategy-stage"},
          {SystemOne, "routing-strategy-system-one"},
          {TaskIntent, "routing-strategy-task-intent"},
          {Classifier, "routing-strategy-classifier"},
          {Capability, "routing-strategy-capability"},
          {Economic, "routing-strategy-economic"}
        ] do
      assert Catalog.doc(module) == slug <> "#what-it-decides", inspect(module)
      assert Catalog.readiness_doc(module) == slug <> "#readiness", inspect(module)
      assert %{id: _} = Ixway.Docs.section(Catalog.readiness_doc(module)), inspect(module)
    end

    for module <- @all -- [Stage, SystemOne, TaskIntent, Classifier, Capability, Economic] do
      assert "routing-profiles#" <> _ = Catalog.doc(module)
      assert Catalog.readiness_doc(module) == Catalog.doc(module)
    end
  end

  test "a schema names only options its strategy accepts, and every accepted one but the hidden" do
    for module <- [
          Stage,
          Capability,
          External,
          Classifier,
          Escalation,
          SystemOne,
          TaskIntent,
          Live,
          Pool
        ] do
      keys = Enum.map(Catalog.options(module), & &1.key)
      assert keys == Enum.uniq(keys), inspect(module)

      for key <- keys do
        refute key in @hidden, "#{inspect(module)} draws #{key}"
      end
    end

    assert Catalog.options(Declared) == []
    assert Catalog.options(CacheShadow) == []
    assert Enum.map(Catalog.options(Live), & &1.key) == [:objective]
    assert Enum.map(Catalog.options(Pool), & &1.key) == [:objective, :window]
    assert Enum.map(Catalog.options(Economic), & &1.key) == [:latency_usd_per_second]

    assert Enum.map(Catalog.options(Stage), & &1.key) ==
             [:capable, :efficient, :confidence_threshold, :picker, :recent_window]

    assert Enum.map(Catalog.options(Capability), & &1.key) ==
             [:task_class, :complexity_level, :min_score_pct, :min_confidence]

    assert Enum.map(Catalog.options(External), & &1.key) ==
             [:route_id, :call, :capable, :efficient, :confidence_threshold, :picker]

    assert Enum.map(Catalog.options(Classifier), & &1.key) ==
             [:model, :prompt_file, :card_file, :call, :capable, :efficient, :threshold]

    assert Enum.map(Catalog.options(Escalation), & &1.key) ==
             [:model, :prompt_file, :call, :capable, :efficient, :epoch, :timeout_ms]

    assert Enum.map(Catalog.options(SystemOne), & &1.key) ==
             [:profile, :purpose, :fallback, :capable, :efficient, :threshold]

    assert Enum.map(Catalog.options(TaskIntent), & &1.key) ==
             [:tasks, :judge, :discovery, :threshold]
  end

  test "every enumerated value and every default passes the strategy's own validation" do
    prompt = Document.shipped(:prompt)
    card = Document.shipped(:card)

    required = %{
      task_class: "code_edit",
      route_id: "auto",
      model: "judge-model",
      prompt_file: prompt,
      card_file: card,
      profile: "judge",
      tasks: [
        %{
          "name" => "subagent",
          "targets" => [%{"backend" => "local", "model" => "qwen3-coder:30b"}]
        }
      ]
    }

    for module <- [Stage, Capability, External, Live, Pool, Economic, TaskIntent] do
      base = defaults(module, required)
      assert {:ok, _} = load(module, base), inspect(module)

      for %{key: key, type: {:enum, choices}} <- Catalog.options(module),
          {_label, value} <- choices,
          other = differing_class(module, key, value, base) do
        assert {:ok, _} = load(module, Map.merge(base, other |> Map.put(to_string(key), value))),
               "#{inspect(module)} #{key}=#{value}"
      end
    end
  end

  test "the option types carry bounds a form can enforce" do
    for module <- @all, option <- Catalog.options(module) do
      assert is_binary(option.label)
      assert Map.has_key?(option, :default)

      case option.type do
        {:enum, choices} -> assert choices != []
        {:number, min, max} -> assert min < max
        {:integer, min, max} -> assert min < max
        type -> assert type in [:class, :text, :judge, :tasks]
      end
    end
  end

  # A document's opts for a strategy: every default the schema states, plus
  # a sample for each required option that has none.
  defp defaults(module, required) do
    for option <- Catalog.options(module), into: %{} do
      value = if is_nil(option.default), do: required[option.key], else: option.default
      {to_string(option.key), value}
    end
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # Choosing a class for one tier can collide with the other tier's default;
  # move the other tier out of the way so the value itself is what is tested.
  defp differing_class(_module, key, value, base) when key in [:capable, :efficient] do
    other = if key == :capable, do: "efficient", else: "capable"

    if base[other] == value,
      do: %{other => Enum.find(~w(light standard frontier), &(&1 != value))},
      else: %{}
  end

  defp differing_class(_module, _key, _value, _base), do: %{}

  defp load(module, opts) do
    document = %{
      "intents" => [
        %{
          "name" => "ixway/catalogued",
          "capability" => "standard",
          "targets" => [%{"backend" => "local", "model" => "qwen3-coder:30b"}],
          "strategy" => %{"module" => inspect(module), "opts" => opts}
        }
      ]
    }

    [config] = GatewayConfig.to_runtime!(document)[:intents]
    {:ok, Intent.from_config!(config)}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end
end
