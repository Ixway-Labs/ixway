defmodule Ixway.ManagementNavigationTest do
  use ExUnit.Case, async: true
  alias Ixway.Management.Navigation

  test "only a path on the independently configured HTTPS origin can be linked" do
    assert {:ok, "https://portal.example.invalid/orgs/abc-123"} =
             Navigation.validate(
               "https://portal.example.invalid/orgs/abc-123",
               "https://portal.example.invalid"
             )

    for url <- [
          "//portal.example.invalid/orgs/a",
          "http://portal.example.invalid/orgs/a",
          "javascript:alert(1)",
          "https://portal.example.invalid.attacker.invalid/",
          "https://user@portal.example.invalid/",
          "https://portal.example.invalid:444/",
          "https://portal.example.invalid:bad/",
          "https://portal.example.invalid:999999/",
          "https://portal.example.invalid/?return_to=https://attacker.invalid",
          "https://portal.example.invalid/#secret",
          "https://portal.example.invalid/../redirect",
          "https://portal.example.invalid/%2f%2fattacker.invalid",
          "https://portal.example.invalid\\@attacker.invalid/",
          "https://portal.example.invalid/\r\nother",
          "https://portal.example.invalid//attacker.invalid"
        ] do
      assert :error = Navigation.validate(url, "https://portal.example.invalid"), url
    end

    for origin <- [
          nil,
          "",
          "https://portal.example.invalid/path",
          "https://portal.example.invalid?query",
          "https://user@portal.example.invalid"
        ] do
      assert :error = Navigation.validate("https://portal.example.invalid/", origin)
    end
  end
end
