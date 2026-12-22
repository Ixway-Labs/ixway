defmodule Ixway.SavedQueriesTest do
  use Ixway.DataCase, async: true

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Execution.Project
  alias Ixway.Query.Spec
  alias Ixway.SavedQueries

  setup do
    author = operator()
    viewer = operator()
    {:ok, spec} = Spec.parse(%{"from" => "requests", "aggregate" => [%{"count" => true}]})
    %{author: author, viewer: viewer, spec: spec}
  end

  test "private query IDs and pins do not reveal their author to another viewer", ctx do
    {:ok, saved} = SavedQueries.save(ctx.author, "Private team query", ctx.spec)
    assert :ok = SavedQueries.pin(ctx.author, saved.id, true)

    assert SavedQueries.get(saved.id) == nil
    assert SavedQueries.get(ctx.viewer, saved.id) == nil
    assert SavedQueries.list(ctx.viewer) == []
    assert SavedQueries.pinned(ctx.viewer) == []
    assert SavedQueries.pinned() == []
    assert {:error, :not_found} = SavedQueries.pin(ctx.viewer, saved.id, true)
    assert {:error, :not_found} = SavedQueries.delete(ctx.viewer, saved.id)
    assert [visible] = SavedQueries.pinned(ctx.author)
    assert visible.id == saved.id
  end

  test "project shared definitions have per-viewer pins and disappear on grant removal", ctx do
    viewer = Repo.update!(Ecto.Changeset.change(ctx.viewer, role: "member"))
    grant = grant(viewer, Project.default_id())

    assert {:error, :project_required} =
             SavedQueries.save(ctx.author, "Shared", ctx.spec, shared: true)

    {:ok, saved} =
      SavedQueries.save(ctx.author, "Shared", ctx.spec,
        shared: true,
        project_id: Project.default_id()
      )

    assert SavedQueries.get(viewer, saved.id).id == saved.id
    assert :ok = SavedQueries.pin(viewer, saved.id, true)
    assert SavedQueries.pinned(ctx.author) == []
    assert [%{id: id}] = SavedQueries.pinned(viewer)
    assert id == saved.id
    assert {:error, :not_found} = SavedQueries.delete(viewer, saved.id)

    stale = Access.scope(viewer)
    Repo.delete!(grant)
    assert SavedQueries.get(stale, saved.id) == nil
    assert SavedQueries.pinned(stale) == []
    assert {:error, :not_found} = SavedQueries.pin(stale, saved.id, false)
  end

  test "an audience requires the author's current project authority", ctx do
    outsider = Repo.update!(Ecto.Changeset.change(ctx.viewer, role: "member"))

    assert {:error, :forbidden} =
             SavedQueries.save(outsider, "Wrong audience", ctx.spec,
               shared: true,
               project_id: Project.default_id()
             )

    assert SavedQueries.list(outsider) == []
  end

  test "a project member can view an explicitly shared definition without acquiring author permissions",
       ctx do
    member = user_fixture(%{role: "member"})

    %AccessGrant{}
    |> AccessGrant.changeset(%{
      user_id: member.id,
      project_id: Project.default_id(),
      role: "member"
    })
    |> Repo.insert!()

    {:ok, saved} =
      SavedQueries.save(ctx.author, "Member audience", ctx.spec,
        shared: true,
        project_id: Project.default_id()
      )

    assert SavedQueries.get(member, saved.id).id == saved.id
    refute Access.allowed?(Access.scope(member), :aggregate_read, Project.default_id())
    assert :ok = SavedQueries.pin(member, saved.id, true)

    assert {:error, :forbidden} =
             SavedQueries.save(member, "Delegate share", ctx.spec,
               shared: true,
               project_id: Project.default_id()
             )
  end

  test "saved definitions exclude supplied results and refuse recognizable credentials", ctx do
    assert {:error, :invalid_name} =
             SavedQueries.save(ctx.author, %{"forged" => "name"}, ctx.spec)

    assert {:error, :invalid_spec} =
             SavedQueries.save(ctx.author, "Results", %{"from" => "projects", "rows" => [1]})

    assert {:error, :credential_in_spec} =
             SavedQueries.save(ctx.author, "sk-proj-" <> String.duplicate("a", 24), ctx.spec)

    {:ok, saved} = SavedQueries.save(ctx.author, "Canonical", ctx.spec)
    refute Map.has_key?(saved.spec, "rows")
    refute Map.has_key?(saved.spec, "result")
    refute Map.has_key?(saved.spec, "credentials")
  end

  test "shared people and content literals require the viewer's disclosure grants before any definition read",
       ctx do
    analyst = user_fixture(%{role: "member"})
    analyst_grant = grant(analyst, Project.default_id())
    member = user_fixture(%{role: "member"})

    Repo.insert!(
      AccessGrant.changeset(%AccessGrant{}, %{
        user_id: member.id,
        project_id: Project.default_id(),
        role: "member"
      })
    )

    {:ok, people} =
      Spec.parse(%{
        "from" => "requests",
        "where" => %{"user" => "private-person-claim"},
        "aggregate" => [%{"count" => true}]
      })

    {:ok, content} =
      Spec.parse(%{
        "from" => "sessions",
        "where" => %{"purpose" => %{"contains" => "private-purpose-claim"}}
      })

    sensitive =
      for {name, spec} <- [{"People definition", people}, {"Content definition", content}] do
        {:ok, saved} =
          SavedQueries.save(ctx.author, name, spec,
            shared: true,
            project_id: Project.default_id()
          )

        saved
      end

    for viewer <- [analyst, member], saved <- sensitive do
      assert SavedQueries.get(viewer, saved.id) == nil
      assert SavedQueries.load(viewer, saved.id) == {:error, :not_found}
      assert SavedQueries.pin(viewer, saved.id, true) == {:error, :not_found}
      assert SavedQueries.pinned(viewer) == []
      assert SavedQueries.list(viewer) == []
    end

    analyst_grant =
      Repo.update!(
        Ecto.Changeset.change(analyst_grant,
          people_read: true,
          content_read: true
        )
      )

    for saved <- sensitive do
      assert SavedQueries.get(analyst, saved.id).id == saved.id
      assert :ok = SavedQueries.pin(analyst, saved.id, true)
      assert SavedQueries.get(ctx.author, saved.id).id == saved.id
    end

    assert length(SavedQueries.pinned(analyst)) == 2

    stale = Access.scope(analyst)
    Repo.update!(Ecto.Changeset.change(analyst_grant, people_read: false, content_read: false))
    assert SavedQueries.list(stale) == []
    assert SavedQueries.pinned(stale) == []
    for saved <- sensitive, do: assert(SavedQueries.get(stale, saved.id) == nil)
  end

  test "suspension invalidates previously resolved scope and all saved-query operations", ctx do
    {:ok, saved} = SavedQueries.save(ctx.author, "Before suspension", ctx.spec)
    scope = Access.scope(ctx.author)
    Repo.update!(Ecto.Changeset.change(ctx.author, status: "suspended"))
    assert SavedQueries.get(scope, saved.id) == nil
    assert SavedQueries.list(scope) == []
    assert {:error, :forbidden} = SavedQueries.save(scope, "Later", ctx.spec)
  end

  defp operator do
    user_fixture()
    |> Ecto.Changeset.change(role: "operator", status: "active")
    |> Repo.update!()
  end

  defp grant(user, project_id) do
    %AccessGrant{}
    |> AccessGrant.changeset(%{user_id: user.id, project_id: project_id, role: "analyst"})
    |> Repo.insert!()
  end
end
