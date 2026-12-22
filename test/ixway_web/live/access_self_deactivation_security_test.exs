defmodule IxwayWeb.AccessSelfDeactivationSecurityTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessAudit, User, UserToken}
  alias Ixway.Repo

  setup %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    other = user_fixture(%{role: "owner"})
    {:ok, view, _html} = live(log_in_user(conn, owner), "/configure/access")
    %{owner: owner, other: other, view: view}
  end

  test "forged self suspend event cannot deactivate the signed-in owner", ctx do
    before = Repo.get!(User, ctx.owner.id)
    sessions = tokens(ctx.owner.id)
    allowed = allowed_audits()

    render_click(ctx.view, "suspend", %{
      "id" => ctx.owner.id,
      "version" => to_string(before.access_version)
    })

    assert Repo.get!(User, ctx.owner.id) == before
    assert tokens(ctx.owner.id) == sessions
    assert allowed_audits() == allowed
    assert Repo.get!(User, ctx.other.id).status == "active"
    assert render(ctx.view) =~ "You cannot deactivate your own account."
    assert Process.alive?(ctx.view.pid)
  end

  for status <- ~w(pending suspended closed) do
    @status status
    test "forged self editor submission cannot transition the current account to #{@status}",
         ctx do
      before = Repo.get!(User, ctx.owner.id)
      sessions = tokens(ctx.owner.id)
      allowed = allowed_audits()

      render_submit(ctx.view, "update_user", %{
        "account" => %{
          "id" => ctx.owner.id,
          "version" => to_string(before.access_version),
          "status" => @status
        }
      })

      assert Repo.get!(User, ctx.owner.id) == before
      assert tokens(ctx.owner.id) == sessions
      assert allowed_audits() == allowed
      assert render(ctx.view) =~ "You cannot deactivate your own account."
      assert Process.alive?(ctx.view.pid)
    end
  end

  defp tokens(id), do: Repo.all(from t in UserToken, where: t.user_id == ^id, order_by: t.id)

  defp allowed_audits,
    do: Repo.all(from a in AccessAudit, where: a.outcome == "allowed", order_by: a.id)
end
