defmodule Ixway.DataCaseKeyCacheTest do
  # Each test leaves an `ask` key in the node-global credential snapshot. Run
  # in either order, the second test's setup sees the first one's key unless
  # `Ixway.DataCase` resets the snapshot when the synchronous owner exits.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys

  setup do
    assert Keys.key_for_role("ask") == :error
    :ok
  end

  for name <- ["first", "second"] do
    test "a warmed ask key from the #{name} test stays with that test" do
      assert {:ok, _key, _token} = Keys.create_key(%{name: "leak-#{unquote(name)}", role: "ask"})
      Keys.warm_cache()
      assert {:ok, _key} = Keys.key_for_role("ask")
    end
  end
end
