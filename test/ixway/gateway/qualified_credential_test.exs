defmodule Ixway.Gateway.QualifiedCredentialTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Key, Keys}

  test "qualified credentials retain their kind through publication and revoke normally" do
    assert {:ok, key, token} = Keys.create_key(%{name: "strict-qualified", status: "qualified"})
    assert {:ok, %{id: id, status: "qualified"}} = Keys.authenticate(token)
    assert id == key.id
    refute Key.changeset(key, %{status: "active"}).valid?
    assert Key.changeset(key, %{status: "revoked"}).valid?
    assert {:ok, _} = Keys.revoke_key(key.name)
    assert :error = Keys.authenticate(token)
  end

  test "an already issued active token cannot acquire a new contract behind an old node" do
    assert {:ok, key, _token} = Keys.create_key(%{name: "ordinary-qualified-transition"})
    refute Key.changeset(key, %{status: "qualified"}).valid?
  end
end
