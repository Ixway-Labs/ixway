defmodule Ixway.Security.BearerTest do
  use ExUnit.Case, async: true
  import Bitwise

  alias Ixway.Security.Bearer

  test "the scheme is case-insensitive and the credential is returned byte-for-byte" do
    for scheme <- ["Bearer", "bearer", "BEARER", "bEaReR"] do
      assert Bearer.token(scheme <> " ixk_AbC") == {:ok, "ixk_AbC"}
    end
  end

  test "other schemes, a missing separator and look-alike bytes are not Bearer credentials" do
    for value <- ["Basic dXNlcg==", "Bearerixk_x", "Bearer", "Bea rer x", <<"Bearer", 0xA0, "x">>] do
      assert Bearer.token(value) == :error
    end

    # Only B and b fold to b; a high-bit byte is never the scheme.
    assert Bearer.token(<<0x42 ||| 0x80, "earer x">>) == :error
    assert Bearer.token(nil) == :error
  end

  test "tokens keeps every Bearer header in order; single requires exactly one header" do
    assert Bearer.tokens(["bearer a", "Basic b", "Bearer c"]) == ["a", "c"]
    assert Bearer.single(["BEARER a"]) == "a"
    assert Bearer.single(["Bearer a", "Bearer b"]) == nil
    assert Bearer.single(["Basic a"]) == nil
    assert Bearer.single([]) == nil
  end
end
