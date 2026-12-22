defmodule Mix.Tasks.Ixway.Capabilities.ProposeTest do
  @moduledoc """
  The table proposes a class and never declares one (ADR-0084 decision 8).

  `rows/0` is what is exercised rather than `run/1`. The two things worth
  asserting are the band arithmetic and the "no rows at all" case — a model
  released since the last seed must print with an empty suggestion rather
  than a guess.

  `async: false`: reads `Ixway.Gateway.Registry`'s configured backends and
  writes `Ixway.Gateway.Capability`'s node-global descriptors.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.Score
  alias Ixway.Gateway.{Capability, Registry}
  alias Mix.Tasks.Ixway.Capabilities.Propose

  setup do
    previous = Application.get_env(:ixway, Ixway.Gateway, [])

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(previous,
        backends: [
          %{
            id: "cloud",
            dialect: :anthropic,
            engine: :ollama,
            base_url: "http://127.0.0.1:11434",
            auth: :none,
            models: ["frontier-model", "middling-model", "small-model", "brand-new-model"],
            priority: 10
          }
        ],
        intents: [],
        aliases: [],
        baseline: nil,
        declared_capabilities: []
      )
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, previous)
      Registry.reload()
      Capability.reset()
    end)

    {:ok, _} =
      Capabilities.ensure_source(%{
        name: "epoch_ai",
        display_name: "Epoch AI",
        trust_weight: 1.0,
        default_provenance: "measured_external",
        license: "CC-BY-4.0",
        terms_url: nil,
        attribution_text: "credit epoch",
        refresh_interval_s: nil
      })

    {:ok, _} = Capabilities.enable_source("epoch_ai", true)
    :ok
  end

  test "with no rows at all, every model prints unsuggested" do
    {:ok, _} = Capabilities.rebuild()

    rows = Propose.rows()

    assert length(rows) == 4
    assert Enum.all?(rows, &is_nil(&1.suggested_class))
    assert Enum.all?(rows, &(&1.sources == []))
  end

  describe "with a seeded table" do
    setup do
      # A cohort of four. Percentiles: frontier 1.0, middling 0.667, small
      # 0.333, ballast 0.0 — so the bands land on either side of 0.8 and 0.4.
      seed("code_repair", [
        {"frontier-model", 0.95},
        {"middling-model", 0.7},
        {"small-model", 0.4},
        {"ballast-model", 0.1}
      ])

      seed("agentic_tool_use", [
        {"frontier-model", 0.9},
        {"middling-model", 0.6},
        {"small-model", 0.3},
        {"ballast-model", 0.05}
      ])

      {:ok, _} = Capabilities.rebuild()
      :ok
    end

    test "the band names a class, with the sources and cohort beside it" do
      rows = Map.new(Propose.rows(), &{&1.model, &1})

      assert rows["frontier-model"].suggested_class == "frontier"
      assert rows["frontier-model"].sources == ["epoch_ai"]
      assert rows["frontier-model"].cohort_n == 4
      assert rows["frontier-model"].classes == ["agentic_tool_use", "code_repair"]

      assert rows["middling-model"].suggested_class == "standard"
      assert rows["small-model"].suggested_class == "light"
    end

    test "a model the table cannot speak for is listed, not filled in" do
      rows = Map.new(Propose.rows(), &{&1.model, &1})

      assert rows["brand-new-model"].suggested_class == nil
      assert rows["brand-new-model"].score == nil
      assert rows["brand-new-model"].cohort_n == nil
    end

    test "a model in the table but not in the pool is not proposed for" do
      # `ballast-model` exists only to give the cohort a floor. Proposals are
      # about the pool the operator actually serves.
      refute Enum.any?(Propose.rows(), &(&1.model == "ballast-model"))
    end

    test "it writes nothing — not a class, not a descriptor, not a row" do
      before_scores = Repo.aggregate(Score, :count)
      before_descriptors = length(Capability.all())

      _rows = Propose.rows()

      assert Repo.aggregate(Score, :count) == before_scores
      assert length(Capability.all()) == before_descriptors
      # And most of all: no model gained a class from its own percentile.
      assert Enum.all?(Capability.all(), fn {_key, descriptor} -> descriptor.class == nil end)
    end

    test "the proposal is JSON-encodable, because --json is the machine path" do
      assert {:ok, _encoded} = Jason.encode(Propose.rows())
    end
  end

  defp seed(task_class, models) do
    now = DateTime.utc_now()

    rows =
      Enum.map(models, fn {model_ref, raw} ->
        %{
          id: Ecto.UUID.generate(),
          model_ref: model_ref,
          task_class: task_class,
          complexity_level: "unstratified",
          score_raw: raw,
          score_unit: "pass_rate",
          sample_n: 500,
          source: "epoch_ai",
          provenance: "measured_external",
          benchmark_id: task_class <> "_bench",
          benchmark_version: "v1",
          variant: "",
          source_url: "https://example.test",
          observed_at: now,
          ingested_at: now,
          confidence: "medium",
          contaminated: false,
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(Score, rows)
  end
end
