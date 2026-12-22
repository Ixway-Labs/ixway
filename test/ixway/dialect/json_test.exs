defmodule Ixway.Dialect.JsonTest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Json

  describe "replace_top_level_string/3 fidelity" do
    test "replaces the top-level model value, leaving every other byte identical" do
      # Whitespace, key order, and the trailing zero in 0.10 are all
      # load-bearing — assert the full output binary.
      input =
        ~S({"stream": true,  "temperature": 0.10, "model": "claude-opus-5", "messages": [{"role": "user", "content": "hi"}]})

      expected =
        ~S({"stream": true,  "temperature": 0.10, "model": "backend/alias-42", "messages": [{"role": "user", "content": "hi"}]})

      assert Json.replace_top_level_string(input, "model", "backend/alias-42") ==
               {:ok, expected}
    end

    test "preserves whitespace around the colon and after the value" do
      input = ~S({ "model"  :  "x" , "n": 1 })
      expected = ~S({ "model"  :  "y" , "n": 1 })

      assert Json.replace_top_level_string(input, "model", "y") == {:ok, expected}
    end

    test "replaces when the key is not the first member" do
      input = ~S({"max_tokens": 1024, "model": "a"})
      expected = ~S({"max_tokens": 1024, "model": "b"})

      assert Json.replace_top_level_string(input, "model", "b") == {:ok, expected}
    end

    test "preserves unicode content in other members byte-for-byte" do
      input = ~S({"note": "héllo — ünïcode 🚀", "model": "x"})
      expected = ~S({"note": "héllo — ünïcode 🚀", "model": "y"})

      assert Json.replace_top_level_string(input, "model", "y") == {:ok, expected}
    end

    test "handles an escaped backslash at the end of a preceding string value" do
      # The value "c:\\" ends in an escaped backslash immediately before the
      # closing quote — a naive scanner treats that quote as escaped.
      input = ~S({"path": "c:\\", "model": "x"})
      expected = ~S({"path": "c:\\", "model": "y"})

      assert Json.replace_top_level_string(input, "model", "y") == {:ok, expected}
    end

    test "replaces a model value that itself contains escaped quotes" do
      input = ~S({"model": "a\"b", "n": 1})
      expected = ~S({"model": "plain", "n": 1})

      assert Json.replace_top_level_string(input, "model", "plain") == {:ok, expected}
    end

    test "JSON-escapes a replacement value containing quotes" do
      assert Json.replace_top_level_string(~S({"model": "x"}), "model", ~S(quo"ted)) ==
               {:ok, ~S({"model": "quo\"ted"})}
    end
  end

  describe "replace_top_level_string/3 decoys" do
    test "does not touch a nested model key" do
      input = ~S({"metadata": {"model": "x"}, "model": "y"})
      expected = ~S({"metadata": {"model": "x"}, "model": "z"})

      assert Json.replace_top_level_string(input, "model", "z") == {:ok, expected}
    end

    test "does not touch a value string that equals the key name" do
      input = ~S({"note": "model", "model": "y"})
      expected = ~S({"note": "model", "model": "z"})

      assert Json.replace_top_level_string(input, "model", "z") == {:ok, expected}
    end

    test "does not touch model keys inside array elements" do
      input = ~S({"variants": [{"model": "a"}, {"model": "b"}], "model": "real"})
      expected = ~S({"variants": [{"model": "a"}, {"model": "b"}], "model": "routed"})

      assert Json.replace_top_level_string(input, "model", "routed") == {:ok, expected}
    end

    test "does not touch a key:value-looking decoy inside message content with escaped quotes" do
      input =
        ~S({"messages": [{"role": "user", "content": "he said \"model\": \"gpt\""}], "model": "y"})

      expected =
        ~S({"messages": [{"role": "user", "content": "he said \"model\": \"gpt\""}], "model": "z"})

      assert Json.replace_top_level_string(input, "model", "z") == {:ok, expected}
    end

    test "does not match a key that merely starts with the target key" do
      input = ~S({"model_config": "a", "model": "b"})
      expected = ~S({"model_config": "a", "model": "c"})

      assert Json.replace_top_level_string(input, "model", "c") == {:ok, expected}
    end

    test "does not match when the wire key is a prefix of the target key" do
      input = ~S({"mode": "a", "model": "b"})
      expected = ~S({"mode": "a", "model": "c"})

      assert Json.replace_top_level_string(input, "model", "c") == {:ok, expected}
    end
  end

  describe "replace_top_level_string/3 model after large members" do
    # The realistic worst case for the splice: an agent-harness body where
    # multi-MB messages precede the model key. The scanner must skip them
    # without copying and still splice byte-identically.

    test "model after a large string member full of escapes stays byte-identical" do
      # Escaped quotes and backslashes throughout, ending on an escaped
      # backslash — the classic scanner traps, at size.
      content = String.duplicate(~S(he said \"model\": \"x\" c:\\ ), 20_000)
      prefix = ~S({"big": ") <> content <> ~S(", "model": )
      suffix = ~S(, "stream": true})

      input = prefix <> ~S("claude-opus-5") <> suffix
      expected = prefix <> ~S("backend/alias-42") <> suffix

      assert Json.replace_top_level_string(input, "model", "backend/alias-42") ==
               {:ok, expected}
    end

    test "model after a large nested messages array stays byte-identical" do
      messages =
        Enum.map_join(1..5_000, ", ", fn i ->
          ~S({"role": "user", "content": [{"type": "text", "text": "turn ) <>
            Integer.to_string(i) <>
            ~S( with a decoy \"model\": \"gpt\" inside"}], "n": ) <>
            Integer.to_string(i) <> "}"
        end)

      prefix = ~S({"messages": [) <> messages <> ~S(], "model": )
      suffix = "}"

      input = prefix <> ~S("claude-opus-5") <> suffix
      expected = prefix <> ~S("routed-model") <> suffix

      assert Json.replace_top_level_string(input, "model", "routed-model") ==
               {:ok, expected}
    end
  end

  describe "replace_top_level_string/3 errors" do
    test "empty object" do
      assert Json.replace_top_level_string("{}", "model", "x") == :error
      assert Json.replace_top_level_string("{ }", "model", "x") == :error
    end

    test "key absent at the top level" do
      assert Json.replace_top_level_string(~S({"a": "b"}), "model", "x") == :error
    end

    test "key present only in a nested object" do
      assert Json.replace_top_level_string(~S({"metadata": {"model": "x"}}), "model", "y") ==
               :error
    end

    test "model value is not a string" do
      assert Json.replace_top_level_string(~S({"model": 123}), "model", "x") == :error
      assert Json.replace_top_level_string(~S({"model": null}), "model", "x") == :error
      assert Json.replace_top_level_string(~S({"model": ["a"]}), "model", "x") == :error
    end

    test "top-level array" do
      assert Json.replace_top_level_string(~S([{"model": "x"}]), "model", "y") == :error
    end

    test "malformed JSON returns :error instead of raising" do
      assert Json.replace_top_level_string(~S({"model": "unterminated), "model", "x") == :error
      assert Json.replace_top_level_string(~S({"model" "x"}), "model", "y") == :error
      assert Json.replace_top_level_string(~S({"mo), "model", "x") == :error
      assert Json.replace_top_level_string("not json at all", "model", "x") == :error
      assert Json.replace_top_level_string("", "model", "x") == :error
    end
  end

  describe "prepend_top_level_members/2" do
    test "inserts members after the opening brace and keeps every client byte" do
      input = ~S(  {"model": "m",  "temperature": 0.10})

      assert {:ok, out} =
               Json.prepend_top_level_members(input, [{"reasoning_effort", "low"}])

      assert IO.iodata_to_binary(out) ==
               ~S(  {"reasoning_effort":"low","model": "m",  "temperature": 0.10})
    end

    test "works on the iodata a model splice returns" do
      {:ok, spliced} = Json.splice_top_level_string(~S({"model":"a","x":1}), "model", "b")

      assert {:ok, out} =
               Json.prepend_top_level_members(spliced, [{"thinking", %{"type" => "disabled"}}])

      assert Jason.decode!(IO.iodata_to_binary(out)) == %{
               "thinking" => %{"type" => "disabled"},
               "model" => "b",
               "x" => 1
             }
    end

    test "refuses an empty object, an array and malformed input" do
      assert Json.prepend_top_level_members("{}", [{"a", 1}]) == :error
      assert Json.prepend_top_level_members("[1]", [{"a", 1}]) == :error
      assert Json.prepend_top_level_members("nope", [{"a", 1}]) == :error
    end
  end
end
