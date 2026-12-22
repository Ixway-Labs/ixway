defmodule Ixway.Shape.Families.CompactionTest do
  @moduledoc """
  The first lossless family: a self-verifying byte-inverse over uniform JSON
  arrays, reporting under the same name and the same floors as the
  would-compress estimate, so the projected saving and the delivered one
  describe one thing.
  """

  # The family is pure, but the last describe configures `Ixway.Shape`'s
  # family list through the application env, which any concurrent test that
  # reaches the `:shape` arm would read.
  use ExUnit.Case, async: false

  alias Ixway.Observe.WouldCompress
  alias Ixway.Shape
  alias Ixway.Shape.Families.Compaction
  alias Ixway.Shape.Sessions
  alias Ixway.Shape.Splicer
  alias Ixway.ShapingSettings

  @floor 1 - 0.15

  defp uniform_rows(count) do
    for i <- 1..count do
      %{
        "id" => i,
        "name" => "item-#{i}",
        "status" => if(rem(i, 2) == 0, do: "active", else: "paused"),
        "score" => i * 1.5,
        "description" => "a description of item number #{i} for the report"
      }
    end
  end

  describe "the behaviour" do
    test "reports under the estimator's name for this fold" do
      assert Compaction.family() == :json_array
      assert WouldCompress.family(Jason.encode!(uniform_rows(5))) == Compaction.family()
    end

    test "a uniform array past the floors is applicable and shapes to a rendering" do
      text = Jason.encode!(uniform_rows(20))

      assert Compaction.applicable?(text, :string)
      assert {:ok, compacted} = Compaction.shape(text, :string)
      assert String.starts_with?(compacted, "[20]{")
      assert byte_size(compacted) <= @floor * byte_size(text)
      assert Compaction.decompact(compacted) == {:ok, uniform_rows(20)}
    end

    test "same input, byte-identical output" do
      text = Jason.encode!(uniform_rows(12))
      assert Compaction.shape(text, :string) == Compaction.shape(text, :string)
    end
  end

  describe "what is not a candidate" do
    test "fewer than five rows, even past the byte floor" do
      rows = for i <- 1..4, do: %{"id" => i, "pad" => String.duplicate("x", 200)}
      text = Jason.encode!(rows)
      assert byte_size(text) >= 512

      refute Compaction.applicable?(text, :string)
      assert Compaction.shape(text, :string) == :skip
    end

    test "a non-uniform array" do
      rows = uniform_rows(9) ++ [%{"id" => 10, "name" => "odd one out"}]
      text = Jason.encode!(rows)

      refute Compaction.applicable?(text, :string)
      assert Compaction.shape(text, :string) == :skip
    end

    test "an array of scalars, an object, and text that is not JSON" do
      for text <- [
            Jason.encode!(Enum.to_list(1..400)),
            Jason.encode!(%{"items" => uniform_rows(20)}),
            String.duplicate("plain words, no structure to fold.\n", 30)
          ] do
        assert byte_size(text) >= 512
        refute Compaction.applicable?(text, :string)
        assert Compaction.shape(text, :string) == :skip
      end
    end

    test "a uniform array under the 512-byte floor" do
      text = Jason.encode!(for i <- 1..5, do: %{"id" => i, "name" => "n#{i}"})
      assert byte_size(text) < 512

      refute Compaction.applicable?(text, :string)
      assert Compaction.shape(text, :string) == :skip

      # The estimator's floor is the same number, applied to the block row.
      refute WouldCompress.eligible?(%{
               byte_len: byte_size(text),
               block_type: "tool_result",
               char_len: String.length(text)
             })
    end

    test "a uniform array whose rendering does not reach the 15% floor" do
      # Two long opaque columns: the keys are a rounding error against the
      # values, so stating them once saves almost nothing.
      rows =
        for i <- 1..10 do
          %{
            "a" => :crypto.hash(:sha256, "a#{i}") |> Base.encode16() |> String.duplicate(3),
            "b" => :crypto.hash(:sha256, "b#{i}") |> Base.encode16() |> String.duplicate(3)
          }
        end

      text = Jason.encode!(rows)

      assert Compaction.applicable?(text, :string)
      assert Compaction.shape(text, :string) == :skip
      assert %{family: :json_array, method: :passthrough} = WouldCompress.estimate(text)
    end

    test "a key carrying a header delimiter disqualifies the array" do
      rows = for i <- 1..8, do: %{"id" => i, "a:b" => String.duplicate("v", 80)}
      refute Compaction.applicable?(Jason.encode!(rows), :string)
    end
  end

  describe "the inverse marker" do
    test "text that merely looks like a rendering is never a candidate" do
      lookalike = Compaction.compact(uniform_rows(20))
      assert byte_size(lookalike) >= 512

      refute Compaction.applicable?(lookalike, :string)
      assert Compaction.shape(lookalike, :string) == :skip
    end

    test "a real array whose cells contain a rendering round-trips to itself" do
      inner = Compaction.compact(uniform_rows(5))

      rows =
        for i <- 1..6 do
          %{"id" => i, "blob" => inner, "header" => "[6]{id:number}", "tail" => "a,b\n\"c\""}
        end

      compacted = Compaction.compact(rows)

      assert String.starts_with?(
               compacted,
               "[6]{blob:string,header:string,id:number,tail:string}\n"
             )

      assert Compaction.decompact(compacted) == {:ok, rows}
    end

    test "a rendering whose count or cells disagree with its header is an error, not a guess" do
      compacted = Compaction.compact(uniform_rows(5))

      assert Compaction.decompact(String.replace(compacted, "[5]{", "[6]{", global: false)) ==
               :error

      [header | body] = String.split(compacted, "\n")
      assert Compaction.decompact(Enum.join([header | tl(body)], "\n")) == :error
      assert Compaction.decompact(header <> "\nnot,enough,cells") == :error
      assert Compaction.decompact("[5]{id:unknown}\n1\n2\n3\n4\n5") == :error
      assert Compaction.decompact("not a header") == :error
    end
  end

  describe "array-form content" do
    test "a single text block is compacted in place, other members kept" do
      text = Jason.encode!(uniform_rows(20))
      block = %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}

      assert Compaction.applicable?([block], :array)
      assert {:ok, [shaped]} = Compaction.shape([block], :array)
      assert shaped["cache_control"] == %{"type" => "ephemeral"}
      assert shaped["type"] == "text"
      assert Compaction.decompact(shaped["text"]) == {:ok, uniform_rows(20)}
    end

    test "several text blocks, an image, or an empty list are declined" do
      text = Jason.encode!(uniform_rows(20))
      text_block = %{"type" => "text", "text" => text}
      image = %{"type" => "image", "source" => %{"type" => "base64", "data" => "AA=="}}

      for value <- [[text_block, text_block], [text_block, image], [image], []] do
        refute Compaction.applicable?(value, :array)
        assert Compaction.shape(value, :array) == :skip
      end
    end

    test "a string is not array-form and a list is not string-form" do
      text = Jason.encode!(uniform_rows(20))
      refute Compaction.applicable?(text, :array)
      refute Compaction.applicable?([%{"type" => "text", "text" => text}], :string)
      assert Compaction.shape(text, :array) == :skip
      assert Compaction.shape([%{"type" => "text", "text" => text}], :string) == :skip
    end
  end

  describe "round trip over generated arrays" do
    # No StreamData here: a seeded generator of uniform arrays with awkward
    # cells — commas, quotes, newlines, carriage returns, the empty string,
    # strings spelled like JSON literals, unicode, nested maps and lists,
    # null-only and mixed columns, and keys with spaces, dots, and quotes.
    @key_pool ~w(id name état status score x.y with"quote tags meta) ++ ["a b", "", "z\r"]
    @strings [
      "",
      "null",
      "true",
      "1.5",
      "a,b",
      ~s(say "hi"),
      "line\nbreak",
      "cr\rlf",
      "日本語 ✓",
      "plain"
    ]

    defp rand(state, bound) do
      {value, state} = :rand.uniform_s(bound, state)
      {value - 1, state}
    end

    defp rand_elem(state, list) do
      {index, state} = rand(state, length(list))
      {Enum.at(list, index), state}
    end

    defp gen_scalar(state, type) do
      case type do
        :int ->
          {n, state} = rand(state, 2_000_000)
          {n - 1_000_000, state}

        :float ->
          {f, state} = :rand.uniform_s(state)
          {n, state} = rand(state, 3)
          {f * :math.pow(10, n * 5 - 5), state}

        :bool ->
          {b, state} = rand(state, 2)
          {b == 1, state}

        :string ->
          rand_elem(state, @strings)
      end
    end

    defp gen_value(state, :nested, depth) when depth < 2 do
      {shape, state} = rand(state, 2)
      {count, state} = rand(state, 3)

      {items, state} =
        Enum.map_reduce(1..count//1, state, fn _i, s ->
          {type, s} = rand_elem(s, [:int, :string, :bool, :nested])
          gen_value(s, type, depth + 1)
        end)

      if shape == 0,
        do: {items, state},
        else: {Map.new(Enum.with_index(items), fn {v, i} -> {"k#{i}", v} end), state}
    end

    defp gen_value(state, :nested, _depth), do: {nil, state}
    defp gen_value(state, type, _depth), do: gen_scalar(state, type)

    # A column is mostly one type, with a sprinkling of nulls and, for some
    # columns, a second type so the `mixed` path is exercised too.
    defp gen_cell(state, {type, mixed?}) do
      {roll, state} = rand(state, 10)

      cond do
        roll == 0 -> {nil, state}
        mixed? and roll == 1 -> gen_scalar(state, :int)
        true -> gen_value(state, type, 0)
      end
    end

    # One to six distinct keys, drawn without replacement.
    defp gen_keys(state, count, pool, acc) when count == 0 or pool == [], do: {acc, state}

    defp gen_keys(state, count, pool, acc) do
      {key, state} = rand_elem(state, pool)
      gen_keys(state, count - 1, List.delete(pool, key), [key | acc])
    end

    defp gen_rows(seed) do
      state = :rand.seed_s(:exsss, {seed, 13, 17})
      {key_count, state} = rand(state, 6)
      {keys, state} = gen_keys(state, key_count + 1, @key_pool, [])

      {columns, state} =
        Enum.map_reduce(keys, state, fn key, s ->
          {type, s} = rand_elem(s, [:int, :float, :bool, :string, :string, :nested])
          {mixed, s} = rand(s, 4)
          {{key, {type, mixed == 0}}, s}
        end)

      {row_count, state} = rand(state, 46)

      {rows, _state} =
        Enum.map_reduce(1..(row_count + 5), state, fn _i, s ->
          Enum.map_reduce(columns, s, fn {key, column}, s2 ->
            {cell, s2} = gen_cell(s2, column)
            {{key, cell}, s2}
          end)
          |> then(fn {pairs, s2} -> {Map.new(pairs), s2} end)
        end)

      rows
    end

    test "compact/1 and decompact/1 are inverses, shape/2 agrees with the estimator, on 300 arrays" do
      shaped =
        for seed <- 1..300, reduce: 0 do
          shaped ->
            rows = gen_rows(seed)
            text = Jason.encode!(rows)

            assert Compaction.compactable?(rows), "seed #{seed}"
            assert Compaction.decompact(Compaction.compact(rows)) == {:ok, rows}, "seed #{seed}"

            case Compaction.shape(text, :string) do
              {:ok, compacted} ->
                assert is_binary(compacted), "seed #{seed}"
                assert Compaction.decompact(compacted) == {:ok, rows}, "seed #{seed}"
                assert byte_size(compacted) <= @floor * byte_size(text), "seed #{seed}"
                assert Compaction.shape(text, :string) == {:ok, compacted}, "seed #{seed}"

                # The estimator's measured number is this family's output.
                assert %{family: :json_array, method: :measured, bytes_after: after_bytes} =
                         WouldCompress.estimate(text)

                assert after_bytes == byte_size(compacted), "seed #{seed}"
                shaped + 1

              :skip ->
                if byte_size(text) >= 512 do
                  assert %{family: :json_array, method: :passthrough} =
                           WouldCompress.estimate(text),
                         "seed #{seed}"
                end

                shaped
            end
        end

      # The property is vacuous if the floors skip everything.
      assert shaped > 150
    end
  end

  describe "through Ixway.Shape.apply/4" do
    setup do
      previous = Application.get_env(:ixway, Shape)
      # A generous deadline: this proves the family's output rides the
      # pipeline, not that it fits the budget on a loaded test node.
      Application.put_env(:ixway, Shape, families: [Compaction], deadline_ms: 5_000)
      # The operator switch on, and no session remembered from another test.
      ShapingSettings.enable()
      Sessions.reset()

      on_exit(fn ->
        ShapingSettings.reset()

        case previous do
          nil -> Application.delete_env(:ixway, Shape)
          config -> Application.put_env(:ixway, Shape, config)
        end
      end)

      :ok
    end

    defp body(rows) do
      Jason.encode!(%{
        "model" => "m",
        "messages" => [
          %{"role" => "user", "content" => "list"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "ls", "input" => %{}}]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "t1", "content" => Jason.encode!(rows)},
              %{"type" => "tool_result", "tool_use_id" => "t2", "content" => "short"},
              %{
                "type" => "tool_result",
                "tool_use_id" => "t3",
                "content" => [%{"type" => "text", "text" => Jason.encode!(rows)}]
              }
            ]
          }
        ]
      })
    end

    test "a string-form and an array-form block are shaped; every other byte is the client's" do
      rows = uniform_rows(40)
      raw = body(rows)

      result =
        Shape.apply(raw, :messages, %{id: "compaction-apply", source: "client_header"}, nil)

      assert result.outcome == :shaped
      assert result.arm == :shape
      assert result.candidates == 3
      assert byte_size(result.body) < byte_size(raw)

      assert [
               %{message_index: 2, block_index: 0, kind: :string, family: :json_array} = first,
               %{message_index: 2, block_index: 2, kind: :array, family: :json_array} = third
             ] = result.blocks

      assert first.bytes_after < first.bytes_before
      assert third.bytes_after < third.bytes_before

      # The forwarded body is valid JSON whose shaped content expands back to
      # the original rows, in both wire forms.
      forwarded = Jason.decode!(result.body)
      [string_block, short_block, array_block] = Enum.at(forwarded["messages"], 2)["content"]

      assert Compaction.decompact(string_block["content"]) == {:ok, rows}
      assert short_block["content"] == "short"
      assert [%{"type" => "text", "text" => text}] = array_block["content"]
      assert Compaction.decompact(text) == {:ok, rows}

      # Byte fidelity outside the spans: putting the client's own span bytes
      # back into the shaped body reproduces the client's body exactly.
      {:ok, in_spans} = Splicer.scan(raw)
      {:ok, out_spans} = Splicer.scan(result.body)
      assert length(in_spans) == 3 and length(out_spans) == 3

      restored =
        Splicer.splice(
          result.body,
          Enum.zip_with(out_spans, in_spans, fn out, orig -> {out, Splicer.slice(raw, orig)} end)
        )

      assert restored == raw
    end

    test "a body whose arrays are under the floors forwards the client's own bytes" do
      raw = body(uniform_rows(2))

      result =
        Shape.apply(raw, :messages, %{id: "compaction-apply", source: "client_header"}, nil)

      assert result.outcome == :unchanged
      assert result.body == raw
      assert result.blocks == []
    end
  end
end
