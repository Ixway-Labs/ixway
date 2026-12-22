defmodule Ixway.Gateway.IntentSessionsTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.IntentSessions

  setup do
    IntentSessions.reset()
    on_exit(&IntentSessions.reset/0)
    :ok
  end

  test "pins the first concrete resolution for an asserted session" do
    first = %{backend: "a", model: "model-a"}
    later = %{backend: "b", model: "model-b"}

    assert {:new, ^first} = IntentSessions.resolve("session", "ixway/frontier", fn -> first end)

    assert {:pinned, ^first} =
             IntentSessions.resolve("session", "ixway/frontier", fn -> later end)
  end

  test "does not share a pin between different intents" do
    one = %{backend: "a", model: "model-a"}
    two = %{backend: "b", model: "model-b"}

    assert {:new, ^one} = IntentSessions.resolve("session", "ixway/one", fn -> one end)
    assert {:new, ^two} = IntentSessions.resolve("session", "ixway/two", fn -> two end)
    assert {:ok, ^one} = IntentSessions.lookup("session", "ixway/one")
    assert {:ok, ^two} = IntentSessions.lookup("session", "ixway/two")
  end

  test "a scoped pin is its own key, and a nil scope is the ordinary pin" do
    plain = %{backend: "a", model: "model-a"}
    ui = %{backend: "b", model: "model-b"}
    review = %{backend: "c", model: "model-c"}

    assert {:new, ^plain} = IntentSessions.resolve("session", "ixway/tasks", fn -> plain end)
    assert {:new, ^ui} = IntentSessions.resolve("session", "ixway/tasks", "ui", fn -> ui end)

    assert {:new, ^review} =
             IntentSessions.resolve("session", "ixway/tasks", "review", fn -> review end)

    assert {:pinned, ^plain} =
             IntentSessions.resolve("session", "ixway/tasks", nil, fn -> review end)

    assert {:ok, ^plain} = IntentSessions.lookup("session", "ixway/tasks")
    assert {:ok, ^plain} = IntentSessions.lookup("session", "ixway/tasks", nil)
    assert {:ok, ^ui} = IntentSessions.lookup("session", "ixway/tasks", "ui")
    assert :none = IntentSessions.lookup("session", "ixway/tasks", "docs")
  end
end
