defmodule Ixway.Gateway.RoutingPolicyTest do
  @moduledoc """
  The one table the request path reads for a default that came from below the
  key (ADR-0086 decision 3).

  `async: false`: writes a node-global ETS table.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.RoutingPolicy

  setup do
    RoutingPolicy.ensure_table()
    RoutingPolicy.reset()
    on_exit(&RoutingPolicy.reset/0)
    :ok
  end

  describe "an empty table" do
    test "answers :none, which is the OSS default" do
      assert RoutingPolicy.lookup(Ecto.UUID.generate()) == :none
      assert RoutingPolicy.all() == []
    end
  end

  describe "lookup/1" do
    test "answers the entry a key was projected to" do
      key_id = Ecto.UUID.generate()
      entry = principal_entry("ixway/auto")

      RoutingPolicy.replace_all([{key_id, entry}])

      assert RoutingPolicy.lookup(key_id) == {:ok, entry}
    end

    test "answers :none for a key with no entry" do
      RoutingPolicy.replace_all([{Ecto.UUID.generate(), principal_entry("ixway/auto")}])

      assert RoutingPolicy.lookup(Ecto.UUID.generate()) == :none
    end

    test "answers :none rather than raising when the table does not exist" do
      # The dev gateway reloads `lib/` on the next request after a merge,
      # before the operator restarts the supervision tree, so the plug can run
      # this code while the owner has not started. A raise here would 500
      # every request that reaches the key-default branch — which is every
      # passthrough request.
      key_id = Ecto.UUID.generate()
      RoutingPolicy.replace_all([{key_id, principal_entry("ixway/auto")}])

      :ets.delete(RoutingPolicy.table())

      assert RoutingPolicy.lookup(key_id) == :none
      assert RoutingPolicy.all() == []
      assert RoutingPolicy.reset() == :ok
    end

    test "answers :none for a non-binary key id" do
      assert RoutingPolicy.lookup(nil) == :none
    end
  end

  describe "replace_all/1" do
    test "replaces rather than merges, so a key that lost its default disappears" do
      stale = Ecto.UUID.generate()
      fresh = Ecto.UUID.generate()

      RoutingPolicy.replace_all([{stale, principal_entry("ixway/auto")}])
      RoutingPolicy.replace_all([{fresh, principal_entry("ixway/frontier")}])

      assert RoutingPolicy.lookup(stale) == :none
      assert {:ok, %{intent: "ixway/frontier"}} = RoutingPolicy.lookup(fresh)
    end
  end

  describe "default_for/1 — the project level (ADR-0250)" do
    test "a project entry resolves as the project's default and yields to the key's own" do
      key_id = Ecto.UUID.generate()
      project_id = Ecto.UUID.generate()

      entry = %{
        intent: "ixway/project",
        level: :project,
        principal_id: nil,
        unit_id: nil,
        unit_path: nil,
        project_id: project_id,
        override: false
      }

      RoutingPolicy.replace_all([{key_id, entry}])

      assert {:ok,
              %{level: :project_default_intent, intent: "ixway/project", subject_id: ^project_id}} =
               RoutingPolicy.default_for(%{id: key_id, default_intent: nil})

      assert {:ok, %{level: :key_default_intent, intent: "ixway/own"}} =
               RoutingPolicy.default_for(%{id: key_id, default_intent: "ixway/own"})
    end
  end

  describe "reset/0" do
    test "forgets every entry" do
      key_id = Ecto.UUID.generate()
      RoutingPolicy.replace_all([{key_id, principal_entry("ixway/auto")}])

      assert RoutingPolicy.reset() == :ok
      assert RoutingPolicy.lookup(key_id) == :none
    end
  end

  defp principal_entry(intent) do
    %{
      intent: intent,
      level: :principal,
      principal_id: Ecto.UUID.generate(),
      unit_id: nil,
      unit_path: nil
    }
  end
end
