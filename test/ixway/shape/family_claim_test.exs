defmodule Ixway.Shape.FamilyClaimTest do
  @moduledoc """
  The `Ixway.Shape.Family.detects/0` promise, which nothing else enforces.

  `Ixway.Shape` classifies a block's text once and offers the block only to
  the family claiming that classification. That is only sound while every
  claiming family's `applicable?/2` implies its claim: a family that says
  `:log` but is applicable to something the classifier calls `:text` would
  simply never be offered a block again, and no other test would notice —
  the outcome would be `:unchanged`, which is also what a family with
  nothing to say returns.

  So this file checks the implication directly, over inputs of every
  classification, and pins the cost coefficients the ceilings are derived
  from as declared rather than accidental.
  """

  # `async: false`: the ceiling cases below put `Ixway.Shape`'s application
  # env to vary the deadline, which every other reader of that key shares.
  # (`applicable?/2` also writes the shaping memo, which the `:shape_memo`
  # group covers for the async modules; a sync module is already excluded.)
  use ExUnit.Case, async: false

  alias Ixway.Shape
  alias Ixway.Shape.Classify
  alias Ixway.Shape.Families.{Compaction, Diff, Log, Search}

  # One input per classification the grammar can return, each comfortably
  # past the families' shared 512-byte floor.
  defp corpus do
    %{
      json_array:
        Jason.encode!(for i <- 1..40, do: %{"id" => i, "name" => "row-#{i}", "ok" => true}),
      json_object: Jason.encode!(%{"result" => String.duplicate("payload ", 100)}),
      search:
        Enum.map_join(1..40, "\n", fn i ->
          "lib/ixway/observe/mod#{rem(i, 5)}.ex:#{i}:  def handle_#{i}(conn) do"
        end),
      log:
        Enum.map_join(1..40, "\n", fn i ->
          "2026-08-20T10:#{String.pad_leading("#{rem(i, 60)}", 2, "0")}:00 INFO  handled #{i}"
        end),
      diff:
        "diff --git a/x.ex b/x.ex\n--- a/x.ex\n+++ b/x.ex\n@@ -1,4 +1,4 @@\n" <>
          Enum.map_join(1..40, "\n", fn i -> "+added line number #{i} of the hunk" end),
      text: String.duplicate("An ordinary paragraph of prose with no structure at all. ", 20)
    }
  end

  describe "every shipped family keeps the promise it makes" do
    test "the corpus classifies as intended, so the implication below is not vacuous" do
      for {expected, text} <- corpus() do
        assert Classify.family(text) == expected,
               "#{expected} sample classified #{Classify.family(text)} — fix the sample"
      end
    end

    test "applicable?/2 implies detects/0, in both wire forms" do
      for family <- Shape.available_families(),
          {classification, text} <- corpus(),
          kind <- [:string, :array] do
        value = if kind == :string, do: text, else: [%{"type" => "text", "text" => text}]

        if family.applicable?(value, kind) do
          assert classification in List.wrap(family.detects()),
                 "#{inspect(family)} is applicable to a #{classification} block in #{kind} form " <>
                   "but claims #{inspect(family.detects())}, so Shape would never offer it one"
        end
      end
    end

    test "each claim is a classification the grammar can actually return" do
      returnable = corpus() |> Map.keys() |> MapSet.new()

      for family <- Shape.available_families(), claim <- List.wrap(family.detects()) do
        assert MapSet.member?(returnable, claim),
               "#{inspect(family)} claims #{inspect(claim)}, which nothing classifies as"
      end
    end

    test "no two lossless families claim the same classification" do
      # The lossless folds are exclusive by grammar. A lossy family may share
      # a claim with the lossless family ahead of it — lossless-first is the
      # rule, and the allowlist's order is what decides — so the exclusivity
      # holds among the lossless ones, and every lossy family declares itself.
      {lossy, lossless} = Enum.split_with(Shape.available_families(), &Shape.lossy?/1)
      claims = Enum.map(lossless, & &1.detects())
      assert claims == Enum.uniq(claims)
      assert lossy != []
      for family <- lossy, do: assert(is_list(family.detects()) or is_atom(family.detects()))
    end
  end

  describe "the declared cost coefficients" do
    setup do
      # Restore whatever was configured, rather than deleting the key: the
      # compiled default (`config/config.exs`) lives there and the next
      # module to read it would otherwise see nothing.
      original = Application.fetch_env(:ixway, Ixway.Shape)

      on_exit(fn ->
        case original do
          {:ok, value} -> Application.put_env(:ixway, Ixway.Shape, value)
          :error -> Application.delete_env(:ixway, Ixway.Shape)
        end
      end)

      :ok
    end

    test "every shipped family declares one, so none is bounded only by the global cap" do
      for family <- Shape.available_families() do
        assert Code.ensure_loaded?(family), "#{inspect(family)} cannot be loaded"

        assert function_exported?(family, :cost_per_byte_ns, 0),
               "#{inspect(family)} declares no cost, so a block of any size is offered to it"

        assert family.cost_per_byte_ns() > 0
      end
    end

    test "json_array is the expensive one, and its ceiling is the tightest" do
      # It parses the text twice and then re-encodes and re-decodes every
      # cell to prove its own losslessness. If this ever stops being true the
      # ceilings need re-measuring, not re-ordering.
      assert Compaction.cost_per_byte_ns() > Log.cost_per_byte_ns()
      assert Compaction.cost_per_byte_ns() > Search.cost_per_byte_ns()
      assert Compaction.cost_per_byte_ns() > Diff.cost_per_byte_ns()

      ceilings = Map.new(Shape.available_families(), &{&1.family(), Shape.block_ceiling(&1)})
      assert ceilings.json_array == Enum.min(Map.values(ceilings))
    end

    test "a ceiling is the deadline divided by the coefficient, and never above the global cap" do
      Application.put_env(:ixway, Ixway.Shape, deadline_ms: 20, max_block_bytes: 128 * 1024)

      assert Shape.block_ceiling(Compaction) == div(20 * 1_000_000, 3 * 360)
      assert Shape.block_ceiling(Compaction) < 128 * 1024

      # A generous deadline is capped by max_block_bytes rather than running away.
      Application.put_env(:ixway, Ixway.Shape, deadline_ms: 10_000, max_block_bytes: 4096)
      assert Shape.block_ceiling(Compaction) == 4096
    end

    test "a family that declares no cost is bounded only by the global cap" do
      Application.put_env(:ixway, Ixway.Shape, max_block_bytes: 9999)

      refute function_exported?(Ixway.ShapeTestFamily, :cost_per_byte_ns, 0)
      assert Shape.block_ceiling(Ixway.ShapeTestFamily) == 9999
    end
  end
end
