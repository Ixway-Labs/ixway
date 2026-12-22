defmodule Ixway.Observe.BlocksEncodingReuseTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.{Blocks, Blocks.Encoder}

  test "public hash agrees with tagged bytes and its identity domain" do
    canonical = %{"type" => "text", "text" => "é👩‍💻"}
    encoded = "m2:s4:texts14:é👩‍💻s4:types4:text"
    assert IO.iodata_to_binary(Encoder.encode(canonical)) == encoded

    assert Blocks.hash(:messages, "user", canonical) ==
             :crypto.hash(:sha256, ["ixway.block.v1\nmessages\nuser\n", encoded])

    assert Blocks.hash(:system, nil, canonical) ==
             :crypto.hash(:sha256, ["ixway.block.v1\nsystem\n-\n", encoded])
  end

  test "stored lengths count canonical bytes and graphemes while the hash uses the same bytes" do
    body = %{
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "é👩‍💻", "cache_control" => %{"type" => "ephemeral"}}
          ]
        }
      ]
    }

    {[block], 1} = Blocks.walk_counted(body)
    encoded = "m2:s4:texts14:é👩‍💻s4:types4:text"
    assert block.hash == :crypto.hash(:sha256, ["ixway.block.v1\nmessages\nuser\n", encoded])
    assert block.byte_len == 42
    assert block.char_len == 30
    refute Map.has_key?(block.canonical, "cache_control")
  end
end
