defmodule Ixway.Capabilities.AliasesTest do
  @moduledoc """
  ADR-0084 decision 3: four recorded methods, two of which route.

  `async: false` — `known_ids/0` reads `Ixway.Gateway.Capability`'s
  node-global ETS descriptors, which this module writes.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Aliases, ModelAlias, SeedWorker}
  alias Ixway.Gateway.Capability

  @epoch_suffixes ~w(minimal low medium high xhigh max none unknown thinking)

  @known MapSet.new([
           "claude-opus-5",
           "claude-sonnet-5",
           "claude-fable-5-1",
           "claude-haiku-4-5",
           "gpt-5.1"
         ])

  setup do
    Capability.reset()
    on_exit(&Capability.reset/0)
    :ok
  end

  describe "resolve/3 — exact" do
    test "a label that is a known id resolves with no variant" do
      assert %{model_ref: "claude-opus-5", match_method: "exact", variant: ""} =
               Aliases.resolve("claude-opus-5", @known, @epoch_suffixes)
    end

    test "an effort suffix is stripped and kept as the variant" do
      assert %{model_ref: "claude-sonnet-5", match_method: "exact", variant: "max"} =
               Aliases.resolve("claude-sonnet-5_max", @known, @epoch_suffixes)
    end

    test "a hyphen-heavy id keeps every hyphen and loses only the suffix" do
      assert %{model_ref: "claude-fable-5-1", match_method: "exact", variant: "high"} =
               Aliases.resolve("claude-fable-5-1_high", @known, @epoch_suffixes)
    end

    test "a thinking budget written as digits is a variant too" do
      assert %{model_ref: "claude-opus-5", variant: "32K"} =
               Aliases.resolve("claude-opus-5_32K", @known, @epoch_suffixes ++ ["32K"])
    end

    test "a suffix that is part of the model's name is not stripped" do
      # `_8B` is a parameter count, not an effort. Stripping it would map a
      # small model's score onto a large one's id — the near-miss the ADR
      # refuses. It stays unresolved instead.
      assert %{model_ref: nil} = Aliases.resolve("qwen3-30b_8B", @known, @epoch_suffixes)
    end
  end

  describe "resolve/3 — proposed_fuzzy" do
    test "a date suffix produces a candidate, not a match" do
      assert %{
               model_ref: "claude-haiku-4-5",
               match_method: "proposed_fuzzy",
               confidence: 0.8
             } = Aliases.resolve("claude-haiku-4-5-20251001", @known, @epoch_suffixes)
    end

    test "a fuzzy candidate is not in the set of methods anything routes on" do
      assert "proposed_fuzzy" not in Aliases.routing_methods()
    end

    test "a near-miss sibling is not resolved at all" do
      # `gpt-5.1-codex` must never resolve to `gpt-5.1`: routing coding
      # traffic on the wrong model's score looks like the router being bad
      # rather than a string bug.
      assert %{model_ref: nil} = Aliases.resolve("gpt-5.1-codex", @known, @epoch_suffixes)
    end

    test "a spelling difference produces a candidate, not a match" do
      known = MapSet.new(["minimax-m2.7", "gpt-oss:120b", "deepseek-v4-pro:0813"])

      for {label, ref} <- [
            {"MiniMax-M2.7", "minimax-m2.7"},
            {"openai/gpt-oss-120b_high", "gpt-oss:120b"},
            {"deepseek-v4-pro-0813_max", "deepseek-v4-pro:0813"}
          ] do
        assert %{model_ref: ^ref, match_method: "proposed_fuzzy", confidence: 0.8} =
                 Aliases.resolve(label, known, @epoch_suffixes)
      end
    end

    test "a respelling never drops a tag or quant" do
      known = MapSet.new(["deepseek-v4-pro:0813", "qwen3.8:27b-mlx"])

      assert %{model_ref: nil} = Aliases.resolve("deepseek-v4-pro", known, @epoch_suffixes)
      assert %{model_ref: nil} = Aliases.resolve("qwen3.8-27b", known, @epoch_suffixes)
    end

    test "a respelling prefers the unnamespaced id and refuses a tie" do
      both = MapSet.new(["gpt-oss:20b", "openai/gpt-oss-20b"])

      assert %{model_ref: "gpt-oss:20b"} =
               Aliases.resolve("gpt-oss-20b_low", both, @epoch_suffixes)

      tie = MapSet.new(["acme/m-1", "other/m-1"])
      assert %{model_ref: nil} = Aliases.resolve("M-1", tie, @epoch_suffixes)
    end

    test "a date strip that lands on nothing known stays unresolved" do
      assert %{model_ref: nil, match_method: "proposed_fuzzy"} =
               Aliases.resolve("mystery-model-20240101", @known, @epoch_suffixes)
    end
  end

  describe "known_ids/0" do
    test "includes an operator's declared model" do
      Capability.put("cloud", "claude-fable-5-1", [:completion], :declared, :frontier)

      assert MapSet.member?(Aliases.known_ids(), "claude-fable-5-1")
    end

    test "includes a model only ever observed" do
      # An observed row claims no class and is still evidence that the model
      # exists here, which is exactly what an alias join needs.
      Capability.put_observed("cloud", "some-new-model")

      assert MapSet.member?(Aliases.known_ids(), "some-new-model")
    end

    test "does not include a model nobody has mentioned" do
      refute MapSet.member?(Aliases.known_ids(), "not-a-model-anyone-configured")
    end
  end

  describe "upsert/3" do
    test "is idempotent on (source, label)" do
      resolution = Aliases.resolve("claude-opus-5", @known, @epoch_suffixes)

      {:ok, _} = Aliases.upsert("epoch_ai", "claude-opus-5", resolution)
      {:ok, _} = Aliases.upsert("epoch_ai", "claude-opus-5", resolution)

      assert [%ModelAlias{model_ref: "claude-opus-5"}] = Aliases.for_source("epoch_ai")
    end

    test "never downgrades an operator's own mapping" do
      {:ok, _} = Aliases.map("epoch_ai", "gpt-5.1-codex", "gpt-5.1", "operator")

      # A later seed re-derives and gets nothing. It must not overwrite.
      unresolved = Aliases.resolve("gpt-5.1-codex", @known, @epoch_suffixes)
      {:ok, _} = Aliases.upsert("epoch_ai", "gpt-5.1-codex", unresolved)

      assert %ModelAlias{model_ref: "gpt-5.1", match_method: "operator_mapped"} =
               Aliases.get("epoch_ai", "gpt-5.1-codex")
    end

    test "an unresolved label is stored with a nil model_ref rather than dropped" do
      {:ok, _} = Aliases.upsert("epoch_ai", "who-knows", Aliases.resolve("who-knows", @known, []))

      assert %ModelAlias{model_ref: nil} = Aliases.get("epoch_ai", "who-knows")
    end
  end

  describe "routable/1 and operator_mapped/1" do
    setup do
      {:ok, _} = Aliases.upsert("epoch_ai", "claude-opus-5", exact("claude-opus-5"))

      {:ok, _} =
        Aliases.upsert("epoch_ai", "claude-haiku-4-5-20251001", fuzzy("claude-haiku-4-5"))

      {:ok, _} = Aliases.map("epoch_ai", "gpt-5.1-codex", "gpt-5.1", "operator")
      :ok
    end

    test "routable/1 omits a fuzzy candidate even though it carries a model_ref" do
      routable = Aliases.routable("epoch_ai")

      assert routable["claude-opus-5"] == "claude-opus-5"
      assert routable["gpt-5.1-codex"] == "gpt-5.1"
      refute Map.has_key?(routable, "claude-haiku-4-5-20251001")
    end

    test "operator_mapped/1 carries only what a person wrote down" do
      assert Aliases.operator_mapped("epoch_ai") == %{"gpt-5.1-codex" => "gpt-5.1"}
    end
  end

  describe "Capabilities.pending_matches/1 and confirm_match/4" do
    setup do
      {:ok, _} = Aliases.upsert("epoch_ai", "MiniMax-M2.7", fuzzy("minimax-m2.7"))
      {:ok, _} = Aliases.upsert("epoch_ai", "minimax-m3", exact("minimax-m3"))
      :ok
    end

    test "lists only proposals, by the model they would name" do
      assert Capabilities.pending_matches(["minimax-m2.7", "minimax-m3"]) == %{
               "minimax-m2.7" => [%{source: "epoch_ai", label: "MiniMax-M2.7"}]
             }
    end

    test "confirming promotes the label and queues one re-fetch of its source" do
      assert {:ok, _} =
               Capabilities.confirm_match("epoch_ai", "MiniMax-M2.7", "minimax-m2.7", "test")

      assert %ModelAlias{match_method: "operator_mapped", model_ref: "minimax-m2.7"} =
               Aliases.get("epoch_ai", "MiniMax-M2.7")

      assert Capabilities.pending_matches(["minimax-m2.7"]) == %{}
      assert_enqueued(worker: SeedWorker, args: %{"source" => "epoch_ai"})
    end

    test "refuses a label that is no longer that proposal" do
      assert {:error, :stale_revision} =
               Capabilities.confirm_match("epoch_ai", "MiniMax-M2.7", "minimax-m3", "test")

      assert {:error, :stale_revision} =
               Capabilities.confirm_match("epoch_ai", "minimax-m3", "minimax-m3", "test")

      refute_enqueued(worker: SeedWorker)
    end
  end

  defp exact(model_ref),
    do: %{model_ref: model_ref, match_method: "exact", confidence: 1.0, variant: ""}

  defp fuzzy(model_ref),
    do: %{model_ref: model_ref, match_method: "proposed_fuzzy", confidence: 0.8, variant: ""}
end
