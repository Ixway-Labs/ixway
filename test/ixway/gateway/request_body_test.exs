defmodule Ixway.Gateway.RequestBodyTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.RequestBody

  @fixture_root Path.expand("../../support/fixtures", __DIR__)

  test "decodes nulls, keys, arrays and numbers with the ingress contract" do
    body =
      ~S({"model":"fixture","optional":null,"values":[true,false,null,0,-0,-0.0,0e1,-0e1,1.25,1e3,9007199254740993]})

    assert RequestBody.decode(body) === legacy_decode(body)
    assert {:ok, %{"optional" => nil, "values" => values}} = RequestBody.decode(body)

    assert values === [
             true,
             false,
             nil,
             0,
             0,
             -0.0,
             0.0,
             0.0,
             1.25,
             1000.0,
             9_007_199_254_740_993
           ]
  end

  test "duplicate members retain their first value, including escaped keys and large maps" do
    padding = Enum.map_join(1..40, ",", &~s("field_#{&1}":#{&1}))
    body = ~S({"model":"first","mo\u0064el":"second",) <> padding <> "}"

    assert {:ok, %{"model" => "first"}} = RequestBody.decode(body)
    assert RequestBody.decode(body) === legacy_decode(body)

    nested = ~S({"nested":{"a":null,"a":false},"nested":{"a":true}})
    assert {:ok, %{"nested" => %{"a" => nil}}} = RequestBody.decode(nested)
    assert RequestBody.decode(nested) === legacy_decode(nested)
  end

  test "unicode and escaped content decode identically without re-encoding the body" do
    bodies = [
      ~S({"text":"héllo 🚀 世界"}),
      ~S({"text":"\u00e9\ud83d\ude80\u0000\b\f\n\r\t\/\\\""}),
      ~S({"text":"before\u2028after","\u006bey":"value"}),
      " \t\r\n" <> ~S({"model":"fixture"}) <> "\n\r\t "
    ]

    for body <- bodies do
      assert {:ok, _parsed} = legacy_decode(body)
      assert RequestBody.decode(body) === legacy_decode(body)
    end
  end

  test "retains the integer token limit, including the minus sign" do
    for token <- [String.duplicate("9", 1024), "-" <> String.duplicate("9", 1023)] do
      body = ~s({"n":#{token}})
      assert {:ok, _parsed} = legacy_decode(body)
      assert RequestBody.decode(body) === legacy_decode(body)
    end

    for token <- [String.duplicate("9", 1025), "-" <> String.duplicate("9", 1024)] do
      body = ~s({"n":#{token}})
      assert RequestBody.decode(body) === {:error, :invalid_json}
      assert RequestBody.decode(body) === legacy_decode(body)
    end
  end

  test "floating point limits and exponent forms agree with Jason" do
    for token <- [
          "1.7976931348623157e308",
          "5e-324",
          "-5e-324",
          "1e-999",
          "-0.0",
          "-0e1",
          "1E+3",
          "1." <> String.duplicate("0", 1024) <> "1",
          "1e" <> String.duplicate("0", 1024) <> "3",
          String.duplicate("9", 1025) <> "e-1025",
          "1e309",
          "-1e309"
        ] do
      body = ~s({"n":#{token}})
      assert RequestBody.decode(body) === legacy_decode(body)
    end
  end

  test "malformed documents, non-objects and trailing values are invalid JSON requests" do
    bodies = [
      "",
      " ",
      "null",
      "true",
      "12",
      ~S("text"),
      "[]",
      ~S([{"model":"fixture"}]),
      "{",
      ~S({"model":),
      ~S({"model":"unterminated}),
      ~S({"model":"fixture",}),
      ~S({"n":01}),
      ~S({"n":+1}),
      ~S({"n":1.}),
      ~S({"n":1e}),
      ~S({"n":NaN}),
      ~S({"text":"\uD800"}),
      ~S({"text":"\uDC00"}),
      ~S({"text":"\uD800\u0041"}),
      ~S({"text":"\uZZZZ"}),
      ~S({"text":"\x41"}),
      ~S({"model":"fixture"}{"model":"other"}),
      ~S({"model":"fixture"} true),
      <<0xEF, 0xBB, 0xBF>> <> "{}",
      ~s({"text":"line\nfeed"}),
      ~S({"text":") <> <<0xC0, 0xAF>> <> ~S("}),
      ~S({"text":") <> <<0xED, 0xA0, 0x80>> <> ~S("}),
      ~S({"text":") <> <<0xF4, 0x90, 0x80, 0x80>> <> ~S("})
    ]

    for body <- bodies do
      assert legacy_decode(body) === {:error, :invalid_json}
      assert RequestBody.decode(body) === {:error, :invalid_json}
    end
  end

  test "every captured request fixture has the same decoded object" do
    paths = Path.wildcard(Path.join(@fixture_root, "**/*.request.json"))
    assert length(paths) > 30

    for path <- paths do
      body = File.read!(path)
      assert {:ok, _parsed} = legacy_decode(body), "invalid captured request: #{path}"
      assert RequestBody.decode(body) === legacy_decode(body), "decoder changed: #{path}"
    end
  end

  test "seeded nested requests preserve every JSON value" do
    Enum.reduce(1..128, :rand.seed_s(:exsss, {7, 2026, 1001}), fn index, rng ->
      {draw, rng} = :rand.uniform_s(10_000, rng)

      body =
        Jason.encode!(%{
          "model" => "fixture-#{rem(draw, 3)}",
          "max_tokens" => draw,
          "temperature" => draw / 10_000,
          "metadata" => %{"null" => nil, "integer" => Integer.pow(10, 80) + draw},
          "messages" => [
            %{"role" => "user", "content" => "#{index}: quoted \"text\", path \\, 世界 🚀\n"},
            %{
              "role" => "assistant",
              "content" => [
                %{"type" => "text", "text" => String.duplicate("héllo\n", rem(draw, 64))},
                %{
                  "type" => "tool_use",
                  "input" => %{"values" => [nil, true, false, draw - 5000, draw / 7, %{}]}
                }
              ]
            }
          ]
        })

      assert RequestBody.decode(body) === legacy_decode(body)
      rng
    end)
  end

  defp legacy_decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = parsed} -> {:ok, parsed}
      _other -> {:error, :invalid_json}
    end
  end
end
