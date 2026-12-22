defmodule Ixway.Observe.NetworkSpecificsTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.NetworkSpecifics

  describe "display_url/1" do
    test "drops credentials and fragment, and masks every query value" do
      assert NetworkSpecifics.display_url(
               "https://user:secret@example.com/docs/page?token=abc123&lang=en&flag#part"
             ) == "https://example.com/docs/page?token=…&lang=…&flag"
    end

    test "keeps a port and path, and passes a plain URL through" do
      assert NetworkSpecifics.display_url("http://localhost:4000/api/health") ==
               "http://localhost:4000/api/health"
    end

    test "a value that is not an absolute URL shows nothing" do
      assert NetworkSpecifics.display_url("$URL") == nil
      assert NetworkSpecifics.display_url("/relative/path") == nil
      assert NetworkSpecifics.display_url("not a url") == nil
    end
  end

  test "no calls read nothing" do
    assert NetworkSpecifics.for_calls(Ecto.UUID.generate(), []) == %{}
  end
end
