defmodule Mix.Tasks.Ixway.Capabilities.AliasTest do
  @moduledoc """
  The only way a fuzzy candidate starts routing (ADR-0084 decision 3).

  `map/2` is what is exercised rather than `run/1`, for the reason
  `mix ixway.models.observed`'s test gives: the task body boots the
  application and the interesting part is the write and the rebuild.

  `async: false`: the rebuild writes `Ixway.Gateway.CapabilityScores`'
  node-global ETS table.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Aliases, Current, ModelAlias, Score}
  alias Ixway.Gateway.CapabilityScores
  alias Mix.Tasks.Ixway.Capabilities.Alias

  setup do
    CapabilityScores.reset()
    on_exit(&CapabilityScores.reset/0)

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

  test "wrong arity prints usage rather than mapping something arbitrary" do
    assert {:error, {:usage, usage}} = Alias.map(["epoch_ai", "label"], nil)
    assert usage =~ "SOURCE"
  end

  test "records the mapping as operator_mapped with who wrote it" do
    {:ok, report} = Alias.map(["epoch_ai", "gpt-5.1-codex", "gpt-5.1"], "operator")

    assert %ModelAlias{
             model_ref: "gpt-5.1",
             match_method: "operator_mapped",
             resolved_by: "operator",
             confidence: 1.0
           } = report.alias
  end

  test "a later automatic resolution never overwrites it" do
    {:ok, _} = Alias.map(["epoch_ai", "gpt-5.1-codex", "gpt-5.1"], "operator")

    unresolved = %{model_ref: nil, match_method: "proposed_fuzzy", confidence: nil, variant: ""}
    {:ok, _} = Aliases.upsert("epoch_ai", "gpt-5.1-codex", unresolved)

    assert %ModelAlias{model_ref: "gpt-5.1", match_method: "operator_mapped"} =
             Aliases.get("epoch_ai", "gpt-5.1-codex")
  end

  test "promoting a label that already has score rows counts immediately" do
    # A `proposed_fuzzy` match writes an alias row and no score rows, so the
    # case that changes on promotion is the one where rows exist under the id
    # already — which is what the rebuild here is for.
    seed_scores("claude-haiku-4-5")

    {:ok, report} = Alias.map(["epoch_ai", "claude-haiku-4-5-20251001", "claude-haiku-4-5"], nil)

    assert report.projected > 0
    assert Repo.get_by(Current, model_ref: "claude-haiku-4-5")
    assert {:ok, _} = CapabilityScores.lookup("claude-haiku-4-5", :code_repair, :unstratified)
  end

  test "the rebuild is reported so an operator can see it happened" do
    seed_scores("claude-haiku-4-5")

    {:ok, report} = Alias.map(["epoch_ai", "x", "claude-haiku-4-5"], nil)

    assert is_integer(report.ranked)
    assert is_integer(report.projected)
  end

  defp seed_scores(model_ref) do
    now = DateTime.utc_now()

    rows =
      Enum.map([{model_ref, 0.9}, {"other-model", 0.1}], fn {ref, raw} ->
        %{
          id: Ecto.UUID.generate(),
          model_ref: ref,
          task_class: "code_repair",
          complexity_level: "unstratified",
          score_raw: raw,
          score_unit: "pass_rate",
          source: "epoch_ai",
          provenance: "measured_external",
          benchmark_id: "bench",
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
