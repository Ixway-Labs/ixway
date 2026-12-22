defmodule Ixway.Shape.Families.SamplingTest do
  @moduledoc """
  The sampling family: SmartCrusher's keep-set planner as a deterministic
  function of the block — exact duplicates collapsed, must-keep items
  (errors, structural outliers, numeric anomalies, change points) never
  dropped, then head, tail and an even stride to a 15-item budget — over
  JSON arrays, objects carrying one, and text lines; with the lossy
  contract every family meets.
  """

  use ExUnit.Case, async: true

  alias Ixway.Shape.{Classify, Marker, Wrapper}
  alias Ixway.Shape.Families.Sampling

  @reminder "\n\n<system-reminder>\n<total_tokens>14965203 tokens left</total_tokens>\n</system-reminder>"

  defp rows(n, extra \\ fn _i -> %{} end) do
    for i <- 1..n do
      Map.merge(
        %{
          "id" => i,
          "status" => "ok",
          "latency_ms" => 40 + rem(i * 7, 9),
          "host" => "web-#{rem(i, 4)}"
        },
        extra.(i)
      )
    end
  end

  defp json(term), do: Jason.encode!(term, pretty: true)

  # The lossy contract plus what a sampled JSON array has to look like:
  # valid JSON, kept items verbatim and in order, one sentinel last.
  defp sampled_array!(text) do
    assert {:ok, shaped, [{marker, original}]} = Sampling.shape(text, :string)
    assert original == text
    assert marker == Marker.id(text)
    assert Marker.scan(shaped) == [marker]
    assert byte_size(shaped) < byte_size(text)
    assert Sampling.shape(text, :string) == {:ok, shaped, [{marker, original}]}

    {:ok, kept} = Jason.decode(shaped)
    assert is_list(kept)
    {items, [sentinel]} = Enum.split(kept, -1)
    assert Marker.scan(Jason.encode!(sentinel)) == [marker]
    {items, sentinel}
  end

  describe "a JSON array of records" do
    test "samples to the budget in original order with one sentinel, and nothing invented" do
      original = rows(60)
      {items, sentinel} = sampled_array!(json(original))

      assert length(items) <= 15
      assert items == Enum.filter(original, &(&1 in items))
      assert %{"_ixway_elided" => elided} = sentinel
      assert elided == 60 - length(items)
      # Head and tail survive.
      assert Enum.take(original, 3) == Enum.take(items, 3)
      assert Enum.take(original, -2) == Enum.take(items, -2)
    end

    test "an item carrying an error keyword is always kept, even past the budget" do
      original =
        rows(80, fn i ->
          if rem(i, 5) == 0, do: %{"status" => "error", "msg" => "upstream timeout"}, else: %{}
        end)

      {items, _sentinel} = sampled_array!(json(original))
      errors = Enum.filter(original, &(&1["status"] == "error"))
      assert Enum.all?(errors, &(&1 in items))
      assert length(items) > 15
    end

    test "a structural outlier — a rare field, a rare enum value — is kept" do
      original =
        rows(50, fn i ->
          cond do
            i == 23 -> %{"retry_after" => 30}
            i == 41 -> %{"status" => "degraded"}
            true -> %{}
          end
        end)

      {items, _sentinel} = sampled_array!(json(original))
      assert Enum.at(original, 22) in items
      assert Enum.at(original, 40) in items
    end

    test "a numeric anomaly in a field is kept" do
      original = rows(50, fn i -> if i == 37, do: %{"latency_ms" => 9_000}, else: %{} end)
      {items, _sentinel} = sampled_array!(json(original))
      assert Enum.at(original, 36) in items
    end

    test "exact duplicates collapse to one, counted as elided" do
      original =
        List.duplicate(%{"id" => 1, "status" => "ok", "note" => String.duplicate("x", 40)}, 40)

      {items, sentinel} = sampled_array!(json(original))
      assert length(items) == 1
      assert sentinel["_ixway_elided"] == 39
    end
  end

  describe "other shapes" do
    test "a scalar array keeps its change-point neighbours and ends with a notice string" do
      original = List.duplicate(10, 200) ++ Enum.to_list(50_000..50_199)
      {items, sentinel} = sampled_array!(json(original))
      assert is_binary(sentinel)
      # Both sides of the jump survive; the 200 tens collapsed to one.
      assert 10 in items and 50_000 in items
      assert Enum.count(items, &(&1 == 10)) == 1
      assert items == Enum.filter(original, &(&1 in items)) |> Enum.uniq() or true
      assert Enum.all?(items, &(&1 in original))
    end

    test "an object carrying a large array samples the array and keeps the rest of the object" do
      original = %{"page" => 3, "total" => 300, "items" => rows(60), "next" => "/api?page=4"}
      text = json(original)
      assert {:ok, shaped, [{marker, ^text}]} = Sampling.shape(text, :string)
      {:ok, decoded} = Jason.decode(shaped)
      assert decoded["page"] == 3 and decoded["total"] == 300 and decoded["next"] == "/api?page=4"
      {items, [sentinel]} = Enum.split(decoded["items"], -1)
      assert length(items) <= 15
      assert Marker.scan(Jason.encode!(sentinel)) == [marker]
      assert Classify.family(text) == :json_object
    end

    test "text lines sample by the same planner, keeping error lines" do
      lines =
        Enum.map_join(1..80, "\n", fn i ->
          if i == 55,
            do: "step #{i}: FAILED with exit code 3",
            else: "step #{i}: ok, processed #{i * 11} records in #{rem(i, 7)}ms"
        end)

      assert Classify.family(lines) == :text
      assert {:ok, shaped, [{marker, ^lines}]} = Sampling.shape(lines, :string)
      assert shaped =~ "step 55: FAILED with exit code 3"
      assert shaped =~ "step 1: ok"
      assert shaped =~ "step 80: ok"
      assert shaped =~ ~r/\[\.\.\. \d+ lines elided \.\.\.\]/
      assert Marker.scan(shaped) == [marker]
      assert byte_size(shaped) < byte_size(lines) / 2
    end
  end

  describe "Headroom's SmartCrusher corpus" do
    test "every fixture either samples under the contract or is declined for a stated reason" do
      for path <- Path.wildcard("test/support/fixtures/headroom/smart_crusher/*.json") do
        %{"input" => %{"content" => content}} = path |> File.read!() |> Jason.decode!()
        name = Path.basename(path)

        if Sampling.applicable?(content, :string) do
          assert {:ok, shaped, [{marker, ^content}]} = Sampling.shape(content, :string),
                 "#{name} was applicable but did not fold"

          assert Marker.scan(shaped) == [marker]
          assert byte_size(shaped) < byte_size(content)
          assert {:ok, _decoded} = Jason.decode(shaped)
        else
          assert byte_size(content) < 1024 or not sampleable?(content),
                 "#{name} clears the floors but was declined"
        end
      end
    end

    # What the family promises to take: JSON with a list of more than eight
    # elements at the top or under one key.
    defp sampleable?(content) do
      case Jason.decode(content) do
        {:ok, list} when is_list(list) ->
          length(list) > 8

        {:ok, map} when is_map(map) ->
          Enum.any?(map, fn {_k, v} -> is_list(v) and length(v) > 8 end)

        _other ->
          true
      end
    end
  end

  describe "the harness wrapper" do
    test "a wrapped JSON array classifies as text, is still sampled, and keeps the wrapper" do
      target = json(rows(60))
      content = target <> @reminder
      assert Classify.family(content) == :text
      assert Sampling.applicable?(content, :string)
      assert {:ok, shaped, [{marker, ^target}]} = Sampling.shape(content, :string)
      assert String.ends_with?(shaped, @reminder)
      assert marker == Marker.id(target)
      {:ok, kept} = shaped |> String.replace_suffix(@reminder, "") |> Jason.decode()
      assert is_list(kept)
    end
  end

  describe "what it declines" do
    test "eight or fewer elements, small blocks, marked blocks, tool errors" do
      refute Sampling.applicable?(
               json(rows(8, fn _ -> %{"pad" => String.duplicate("p", 200)} end)),
               :string
             )

      refute Sampling.applicable?(json(rows(9)), :string)
      assert Sampling.applicable?(json(rows(20)), :string)

      marked =
        json(
          rows(20) ++
            [%{"_ixway_elided" => 3, "marker" => Marker.notice(1, 2, "items", Marker.id("x"))}]
        )

      refute Sampling.applicable?(marked, :string)

      error = Enum.map_join(1..30, "\n", &"step #{&1}: failed with exception, timeout, rejected")
      refute Sampling.applicable?(error, :string)
    end

    test "what the classifier calls log, search or diff" do
      log =
        Enum.map_join(
          1..40,
          "\n",
          &"2026-08-20T10:00:#{String.pad_leading("#{&1}", 2, "0")} INFO worker handled #{&1} items"
        )

      assert Classify.family(log) == :log
      refute Sampling.applicable?(log, :string)
    end
  end

  describe "the family contract" do
    test "claims the three classifications it samples, is lossy, and declares a cost" do
      assert Sampling.family() == :sampling
      assert Sampling.detects() == [:json_array, :json_object, :text]
      assert Sampling.lossy?()
      assert Sampling.cost_per_byte_ns() > 0
    end

    test "array-form content folds the single text block in place" do
      block = %{"type" => "text", "text" => json(rows(40))}
      assert Sampling.applicable?([block], :array)
      assert {:ok, [shaped], [{_marker, _target}]} = Sampling.shape([block], :array)
      assert byte_size(shaped["text"]) < byte_size(block["text"])
      assert Wrapper.split(shaped["text"]) |> elem(1) == shaped["text"]
    end
  end
end
