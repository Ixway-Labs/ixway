defmodule Ixway.Gateway.CapabilityScoresTest do
  @moduledoc """
  The one table the request path reads, and the `unstratified` fallback that
  is the honest half of it (ADR-0084 decision 6).

  `async: false`: writes a node-global ETS table.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.CapabilityScores

  setup do
    CapabilityScores.ensure_table()
    CapabilityScores.reset()
    on_exit(&CapabilityScores.reset/0)
    :ok
  end

  describe "an empty table" do
    test "answers :none to everything, which is the OSS default" do
      assert CapabilityScores.lookup("claude-opus-5", :code_repair, :routine) == :none
      assert CapabilityScores.all() == []
    end
  end

  describe "lookup/3" do
    setup do
      CapabilityScores.replace_all([
        entry({"claude-opus-5", "code_repair", "involved"}, score: 0.9, stratified: true),
        entry({"claude-opus-5", "code_repair", "unstratified"}, score: 0.7, confidence: :high)
      ])

      :ok
    end

    test "reads the level it was asked for" do
      assert {:ok, %{score: 0.9, stratified: true}} =
               CapabilityScores.lookup("claude-opus-5", :code_repair, :involved)
    end

    test "falls back to unstratified, saying so and costing one notch of confidence" do
      # A publisher that never labelled its items measured *something*, and
      # refusing to read it would leave the table unroutable for want of an
      # axis almost nobody publishes. Saying `stratified: false` is what stops
      # "we averaged over every difficulty" reading as "we measured this one".
      assert {:ok, score} = CapabilityScores.lookup("claude-opus-5", :code_repair, :trivial)

      assert score.score == 0.7
      refute score.stratified
      assert score.confidence == :medium
    end

    test "an unstratified lookup does not fall back to itself and re-downgrade" do
      assert {:ok, %{confidence: :high, stratified: false}} =
               CapabilityScores.lookup("claude-opus-5", :code_repair, :unstratified)
    end

    test "a class with no rows at all is :none, not a fallback to another class" do
      assert CapabilityScores.lookup("claude-opus-5", :prose_docs, :routine) == :none
    end

    test "a model with no rows at all is :none" do
      assert CapabilityScores.lookup("some-other-model", :code_repair, :routine) == :none
    end

    test "binaries and atoms name the same key" do
      assert CapabilityScores.lookup("claude-opus-5", "code_repair", "involved") ==
               CapabilityScores.lookup("claude-opus-5", :code_repair, :involved)
    end
  end

  describe "replace_all/1" do
    test "replaces rather than merging, so a superseded model disappears" do
      CapabilityScores.replace_all([entry({"gone", "code_repair", "unstratified"}, [])])
      assert {:ok, _} = CapabilityScores.lookup("gone", :code_repair, :unstratified)

      CapabilityScores.replace_all([entry({"kept", "code_repair", "unstratified"}, [])])

      assert CapabilityScores.lookup("gone", :code_repair, :unstratified) == :none
      assert {:ok, _} = CapabilityScores.lookup("kept", :code_repair, :unstratified)
    end

    test "an empty list empties the table" do
      CapabilityScores.replace_all([entry({"m", "code_repair", "unstratified"}, [])])
      CapabilityScores.replace_all([])

      assert CapabilityScores.all() == []
    end
  end

  describe "downgrade/1" do
    test "walks one notch and floors at unknown" do
      assert CapabilityScores.downgrade(:high) == :medium
      assert CapabilityScores.downgrade(:medium) == :low
      assert CapabilityScores.downgrade(:low) == :unknown
      assert CapabilityScores.downgrade(:unknown) == :unknown
    end

    test "an unrecognized confidence reads as unknown rather than as best" do
      assert CapabilityScores.downgrade(:excellent) == :unknown
    end
  end

  test "confidence_order/0 runs worst to best" do
    assert CapabilityScores.confidence_order() == [:unknown, :low, :medium, :high]
  end

  defp entry(key, opts) do
    {key,
     %{
       score: Keyword.get(opts, :score, 0.5),
       confidence: Keyword.get(opts, :confidence, :medium),
       n_sources: Keyword.get(opts, :n_sources, 1),
       sample_n: Keyword.get(opts, :sample_n),
       stratified: Keyword.get(opts, :stratified, false),
       as_of: Keyword.get(opts, :as_of, DateTime.utc_now())
     }}
  end
end
