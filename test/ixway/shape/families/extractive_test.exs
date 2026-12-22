defmodule Ixway.Shape.Families.ExtractiveTest do
  @moduledoc """
  The extractive-text family: the first lossy family, and the contract
  every lossy family has to meet — deterministic in the block's bytes, a
  marker that redeems to exactly the bytes it replaced, the harness wrapper
  kept verbatim, and the protections that keep it off blocks it must not
  touch. Checked over hand-built prose, Headroom's text corpus, and real
  captured Claude Code tool results.
  """

  use ExUnit.Case, async: true

  alias Ixway.SessionFixture
  alias Ixway.Shape.{Classify, Marker, Splicer, Wrapper}
  alias Ixway.Shape.Families.Extractive

  @reminder "\n\n<system-reminder>\n<total_tokens>14965203 tokens left</total_tokens>\n</system-reminder>"

  # A README-shaped tool result: headings, prose, a few salient lines.
  defp prose(paragraphs \\ 12) do
    Enum.map_join(1..paragraphs, "\n", fn i ->
      [
        "## Section #{i}: background on module #{i}",
        "This section explains, in plain words, how the component behaves under load (part #{i}).",
        "Nothing here is surprising and the wording is deliberately unremarkable (part #{i}).",
        "The handler lives at lib/app/handler_#{i}.ex and retries 3 times before giving up.",
        "ERROR paths log to stderr with exit code #{100 + i} when the retry budget is exhausted.",
        ""
      ]
      |> Enum.join("\n")
    end)
  end

  # What the fold has to satisfy on any target it accepts.
  defp lossy_contract!(target) do
    assert {:ok, shaped, [{marker, original}]} = Extractive.shape(target, :string)
    assert original == target
    assert marker == Marker.id(target)
    assert Marker.scan(shaped) == [marker]
    assert byte_size(shaped) < byte_size(target)
    assert shaped =~ "ixway_retrieve"
    # Deterministic: the same bytes fold to the same bytes.
    assert Extractive.shape(target, :string) == {:ok, shaped, [{marker, original}]}
    shaped
  end

  describe "the fold" do
    test "keeps the anchors and the salient lines, drops the filler, and says what it dropped" do
      target = prose()
      shaped = lossy_contract!(target)
      lines = String.split(target, "\n")
      kept = String.split(shaped, "\n")

      # The first and last three lines are anchors.
      assert Enum.take(lines, 3) == Enum.take(kept, 3)

      assert Enum.take(lines, -3) ==
               kept |> Enum.reject(&String.starts_with?(&1, "[")) |> Enum.take(-3)

      # Salient lines (paths, numbers, error words) survive; filler does not all.
      assert shaped =~ "lib/app/handler_9.ex"
      assert shaped =~ "ERROR paths log to stderr with exit code 109"
      assert shaped =~ ~r/\[\.\.\. \d+ lines elided \.\.\.\]/
      refute Enum.all?(lines, &(&1 in kept))
      # Kept lines stay in their original order (blank lines repeat, so they
      # are left out of the comparison).
      kept_originals = Enum.filter(kept, &(&1 in lines and &1 != ""))
      assert kept_originals == Enum.filter(lines, &(&1 in kept_originals))
    end

    test "keeps about half the bytes, plus the notices" do
      # The budget is half the bytes in kept lines; the elision notices and
      # the marker line sit on top of it.
      target = prose(40)
      shaped = lossy_contract!(target)
      assert byte_size(shaped) <= byte_size(target) * 0.7
    end

    test "Headroom's text corpus folds under the same contract, where it clears the floors" do
      for path <- Path.wildcard("test/support/fixtures/headroom/text_crusher/*.json") do
        %{"input" => %{"content" => content}} = path |> File.read!() |> Jason.decode!()

        if Extractive.applicable?(content, :string) do
          lossy_contract!(content)
        else
          assert byte_size(content) < 1024 or length(String.split(content, "\n")) < 12,
                 "#{Path.basename(path)} clears the floors but was declined"
        end
      end
    end
  end

  describe "real captured Claude Code tool results" do
    test "every applicable block folds, redeems, and keeps its wrapper" do
      raws = SessionFixture.raw_requests("cc-2.1.332-content-bridge")
      {15, raw} = List.keyfind(raws, 15, 0)
      {:ok, spans} = Splicer.scan(raw)

      texts =
        for span <- spans,
            value = raw |> Splicer.slice(span) |> Jason.decode!(),
            text = text_of(value),
            is_binary(text),
            Classify.family(text) == :text,
            do: text

      assert texts != []

      folded =
        for text <- texts, Extractive.applicable?(text, :string) do
          {leading, target, trailing} = Wrapper.split(text)
          assert {:ok, shaped, [{marker, ^target}]} = Extractive.shape(text, :string)
          assert String.starts_with?(shaped, leading)
          assert String.ends_with?(shaped, trailing)
          assert marker == Marker.id(target)
          assert Marker.scan(shaped) == [marker]
          assert byte_size(shaped) < byte_size(text)
          text
        end

      assert folded != [], "no captured block folded; the corpus or the floors changed"
    end

    defp text_of(text) when is_binary(text), do: text
    defp text_of([%{"type" => "text", "text" => text}]), do: text
    defp text_of(_other), do: nil
  end

  describe "the harness wrapper" do
    test "is kept verbatim around the folded target, and the marker redeems to the target alone" do
      # Whitespace before the wrapper belongs to the wrapper, so the target
      # ends at its last real byte.
      target = String.trim_trailing(prose())
      content = target <> @reminder
      assert {:ok, shaped, [{marker, ^target}]} = Extractive.shape(content, :string)
      assert String.ends_with?(shaped, @reminder)
      assert marker == Marker.id(target)
      # The wrapper's own lines never count toward the fold.
      refute shaped |> String.replace(@reminder, "") |> String.contains?("system-reminder")
    end

    test "array-form content folds the single text block in place" do
      block = %{"type" => "text", "text" => prose(), "cache_control" => %{"type" => "ephemeral"}}
      assert Extractive.applicable?([block], :array)
      assert {:ok, [shaped], [{_marker, _target}]} = Extractive.shape([block], :array)
      assert shaped["cache_control"] == %{"type" => "ephemeral"}
      assert byte_size(shaped["text"]) < byte_size(block["text"])
      refute Extractive.applicable?([block, block], :array)
    end
  end

  describe "what it declines" do
    test "below the floors: short blocks and few lines" do
      refute Extractive.applicable?("short\nblock\nof\ntext", :string)
      one_long_line = String.duplicate("a word ", 400)
      refute Extractive.applicable?(one_long_line, :string)
      assert Extractive.applicable?(prose(), :string)
    end

    test "a block already carrying a marker — double compression would launder the original" do
      marked = prose() <> "\n" <> Marker.notice(3, 9, "lines", Marker.id("x"))
      refute Extractive.applicable?(marked, :string)
      assert Extractive.shape(marked, :string) == :skip
    end

    test "a tool error: a small block dense with error keywords is kept whole" do
      error =
        Enum.map_join(1..20, "\n", fn i ->
          "step #{i}: failed with exception in worker, timeout after retries, request rejected"
        end)

      assert byte_size(error) > 1024
      refute Extractive.applicable?(error, :string)
    end

    test "what the classifier calls something else" do
      log =
        Enum.map_join(
          1..30,
          "\n",
          &"2026-08-20T10:00:#{String.pad_leading("#{&1}", 2, "0")} INFO worker handled #{&1} items"
        )

      assert Classify.family(log) == :log
      refute Extractive.applicable?(log, :string)
    end

    test "a fold that would not shrink the block is not applied" do
      # Every line salient and distinct: nothing to drop, so the marker notice
      # would only inflate it.
      dense =
        Enum.map_join(1..14, "\n", &"ERROR #{&1}: lib/a#{&1}.ex:#{&1} FAILED_#{&1} code=#{&1}00")

      assert byte_size(dense) >= 1024 or Extractive.shape(dense, :string) == :skip
    end
  end

  describe "the family contract" do
    test "claims :text, is lossy, and declares a cost" do
      assert Extractive.family() == :extractive_text
      assert Extractive.detects() == :text
      assert Extractive.lossy?()
      assert Extractive.cost_per_byte_ns() > 0
    end
  end
end
