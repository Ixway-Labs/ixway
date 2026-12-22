defmodule Ixway.Observe.VolatilePrefixTest do
  @moduledoc """
  The volatile-prefix detectors are structural parsers, and the known
  false-positive traps do not fire.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.VolatilePrefix

  defp kinds(content), do: content |> VolatilePrefix.scan() |> Enum.map(& &1.kind)

  describe "uuid" do
    test "a canonical 36-character UUID is found, in either case" do
      assert kinds("session 0f8fad5b-d9cb-469f-a165-70867728950e opened") == [:uuid]
      assert kinds("id=0F8FAD5B-D9CB-469F-A165-70867728950E") == [:uuid]
    end

    test "a 32-character dashless hex string is an MD5, not a UUID" do
      assert kinds("0f8fad5bd9cb469fa16570867728950e") == [:hex_hash]
    end

    test "sixteen plain characters are not a raw UUID" do
      # `Ecto.UUID.cast/1` accepts a raw 16-byte binary; a 16-letter word
      # must not slip through that door.
      assert kinds("abcdefghijklmnop") == []
    end
  end

  describe "hex hash" do
    test "sha1 and sha256 lengths are found" do
      sha1 = String.duplicate("a1", 20)
      sha256 = String.duplicate("b2", 32)
      assert kinds("commit #{sha1} tree #{sha256}") == [:hex_hash, :hex_hash]
    end

    test "other lengths and non-hex letters are not" do
      assert kinds(String.duplicate("a1", 21)) == []
      assert kinds(String.duplicate("g1", 20)) == []
    end
  end

  describe "jwt" do
    defp jwt do
      header = Base.url_encode64(~s({"alg":"HS256","typ":"JWT"}), padding: false)
      payload = Base.url_encode64(~s({"sub":"1234567890"}), padding: false)
      "#{header}.#{payload}.dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    end

    test "a three-segment token whose header decodes to a JSON object with alg" do
      assert kinds("Authorization: Bearer #{jwt()}") == [:jwt]
    end

    test "a dotted path segment is not a JWT" do
      assert kinds("lib/ixway/observe.cache.truth") == []
      assert kinds("a.b.c") == []
    end

    test "three segments whose header is not JSON are not a JWT" do
      assert kinds("abcdefghij.klmnopqrst.uvwxyz0123") == []
    end
  end

  describe "iso8601" do
    test "timestamps with and without offsets are found" do
      assert kinds("generated at 2026-08-20T12:00:00Z") == [:iso8601]
      assert kinds("2026-08-20T12:00:00.123456+02:00") == [:iso8601]
      assert kinds("2026-08-20T12:00:00") == [:iso8601]
    end

    test "a bare date is found — it is the classic system-prompt bust" do
      assert kinds("Today's date is 2026-08-20.") == [:iso8601]
    end

    test "version strings and phone numbers are not" do
      assert kinds("v1.2.3-rc.4") == []
      assert kinds("555-867-5309") == []
      assert kinds("2026-13-45") == []
    end
  end

  describe "findings" do
    test "carry an offset and a sample so a report can point at the byte" do
      content = "prefix 0f8fad5b-d9cb-469f-a165-70867728950e suffix"
      [finding] = VolatilePrefix.scan(content)

      assert finding.offset == 7
      assert finding.length == 36
      assert binary_part(content, finding.offset, finding.length) == finding.value
    end

    test "an empty or quiet prompt has none" do
      assert VolatilePrefix.scan("") == []
      assert VolatilePrefix.scan("You are a helpful assistant.") == []
    end
  end
end
