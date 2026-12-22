defmodule Ixway.Demo.Observed.StoreTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.Store

  test "native transcript survives reconstruction and refuses invalid session paths" do
    root = Path.join(System.tmp_dir!(), "observed-store-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    store = Store.new(root)
    id = Ecto.UUID.generate()
    entry = Lemieux.Entry.new(:user, %{"text" => "source investigation"})
    assert :ok = Lemieux.Store.append(store, id, [entry])
    assert {:ok, [^entry]} = Lemieux.Store.read(Store.new(root), id)
    assert {:error, _} = Lemieux.Store.append(store, "../escape", [entry])
  end
end
