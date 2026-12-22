defmodule Ixway.TreeSnapshotTest do
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.Observe.{Session, TokenAttribution}
  alias Ixway.TreeSnapshot

  setup_all do
    %{snapshot: TreeSnapshot.build(store_content: true, tree: true)}
  end

  test "restores every captured column with its exact database value", %{snapshot: snapshot} do
    assert TreeSnapshot.restore(snapshot) == snapshot.session_id
    assert TreeSnapshot.rows() == snapshot.tables
    assert Repo.aggregate(TokenAttribution, :count) > 0
    assert Repo.get!(Session, snapshot.session_id).tree_total_tokens > 0
  end

  for count <- [1, 999] do
    test "a private mutation to #{count} cannot leak into another restore", %{snapshot: snapshot} do
      assert Repo.aggregate(Session, :count) == 0
      TreeSnapshot.restore(snapshot)
      session = Repo.get!(Session, snapshot.session_id)
      assert session.request_count == 15
      Repo.update!(change(session, request_count: unquote(count)))
      assert Repo.get!(Session, session.id).request_count == unquote(count)
    end
  end
end
