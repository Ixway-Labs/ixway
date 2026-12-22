defmodule Ixway.Client.ErrorTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Error

  doctest Ixway.Client.Error

  test "keeps details and drops a non-string message rather than guessing" do
    assert Error.from_body(%{
             "error" => %{"type" => "conflict", "message" => 7, "details" => %{"revision" => 3}}
           }) == %{type: "conflict", message: nil, details: %{"revision" => 3}}
  end
end
