defmodule IxwayWeb.DisplayInteractionTest do
  @moduledoc """
  A display interaction re-checks the viewer's authority but takes neither the
  organization-wide authority lock nor an audit row. Commands keep both
  (ADR-0247; ADR-0149 §5 asks for the lock on sensitive commands only).
  """
  # The lock is observed through a global telemetry handler.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Ecto.Query

  alias Ixway.Accounts.{AccessAudit, User}
  alias Ixway.Repo

  setup :register_and_log_in_owner

  # Advisory lock queries and audit rows issued while `fun` runs.
  defp observed(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ixway, :repo, :query],
      fn _, _, meta, _ ->
        if is_binary(meta.query) and meta.query =~ "pg_advisory_xact_lock", do: send(me, :lock)
      end,
      nil
    )

    before = Repo.aggregate(AccessAudit, :count)

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    {locks(0), Repo.aggregate(AccessAudit, :count) - before}
  end

  defp locks(n) do
    receive do
      :lock -> locks(n + 1)
    after
      0 -> n
    end
  end

  test "a display click takes no lock and writes no audit row", %{conn: conn} do
    {:ok, view, _} = live(conn, "/insights")
    render_async(view)

    assert {0, 0} =
             observed(fn -> view |> element("#purpose-measure-turns") |> render_click() end)

    assert has_element?(view, "#purpose-measure-turns[aria-pressed='true']")
  end

  test "another page's display click is the same", %{conn: conn} do
    {:ok, view, _} = live(conn, "/outputs")
    render_async(view)

    assert {0, 0} = observed(fn -> view |> element("#outputs-hide-files") |> render_click() end)
    assert has_element?(view, "#outputs-hide-files[aria-pressed='true']")
  end

  test "a viewer who lost the page is turned away before the click runs", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _} = live(conn, "/outputs")
    render_async(view)

    Repo.update_all(from(u in User, where: u.id == ^user.id),
      set: [role: "member", people_read: false],
      inc: [access_version: 1]
    )

    assert {0, _} =
             observed(fn ->
               assert {:error, {:redirect, _}} =
                        view |> element("#outputs-hide-files") |> render_click()
             end)
  end
end
