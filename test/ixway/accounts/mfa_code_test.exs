defmodule Ixway.Accounts.MFACodeTest do
  use ExUnit.Case, async: true
  alias Ixway.Accounts.MFA

  @secret "12345678901234567890"

  test "six-digit SHA1 codes match independent RFC 6238 Appendix B vectors" do
    # https://www.rfc-editor.org/rfc/rfc6238#appendix-B publishes eight
    # digits. Reducing its dynamic truncation modulo 10^6 gives these six
    # digit constants; the expected values never call the implementation.
    for {unix_time, expected} <- [
          {59, "287082"},
          {1_111_111_109, "081804"},
          {1_111_111_111, "050471"},
          {1_234_567_890, "005924"},
          {2_000_000_000, "279037"},
          {20_000_000_000, "353130"}
        ] do
      assert MFA.code(@secret, unix_time) == expected
      assert MFA.verify_code(@secret, expected, nil, unix_time) == {:ok, div(unix_time, 30)}
    end
  end

  test "verification admits exactly the neighboring clock steps and fences used steps" do
    expected_step = 37_037_036

    for unix_time <- [
          1_111_111_050,
          1_111_111_079,
          1_111_111_080,
          1_111_111_109,
          1_111_111_110,
          1_111_111_139
        ] do
      assert MFA.verify_code(@secret, "081804", nil, unix_time) == {:ok, expected_step}

      assert MFA.verify_code(@secret, "081804", expected_step - 1, unix_time) ==
               {:ok, expected_step}

      assert MFA.verify_code(@secret, "081804", expected_step, unix_time) ==
               {:error, :invalid_code}

      assert MFA.verify_code(@secret, "081804", expected_step + 1, unix_time) ==
               {:error, :invalid_code}
    end

    for unix_time <- [1_111_111_049, 1_111_111_140] do
      assert MFA.verify_code(@secret, "081804", nil, unix_time) == {:error, :invalid_code}
    end
  end

  test "verification rejects malformed codes without truncating or coercing them" do
    for code <- [nil, 81_804, %{}, [], "81804", "0081804", "081804 ", " 081804", "abcdef"] do
      assert MFA.verify_code(@secret, code, nil, 1_111_111_109) == {:error, :invalid_code}
    end
  end
end
