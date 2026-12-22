defmodule Ixway.Gateway.InternalAuthTest do
  @moduledoc """
  The per-boot role assertion accepts exactly the roles ixway mints keys
  for. `ask` is the third (ADR-0069): the Ask loop presents it on its
  loopback, and the key changeset has to mint it or the assertion can never
  resolve to a key.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Gateway.{InternalAuth, Key}

  test "headers/1 asserts the ask role with the per-boot token" do
    headers = InternalAuth.headers("ask")

    assert {"x-ixway-internal-role", "ask"} in headers

    assert Enum.any?(
             headers,
             &match?({"x-ixway-internal-token", token} when is_binary(token), &1)
           )
  end

  test "a role nobody mints is refused at the call site" do
    assert_raise FunctionClauseError, fn -> InternalAuth.headers("librarian") end
  end

  test "the key changeset mints role: ask" do
    changeset = Key.changeset(%Key{}, %{name: "ask", role: "ask"})
    assert changeset.valid?

    refute Key.changeset(%Key{}, %{name: "ask", role: "librarian"}).valid?
  end
end
