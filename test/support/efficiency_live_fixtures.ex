defmodule IxwayWeb.EfficiencyLiveFixtures do
  @moduledoc "Project boundaries and asynchronous loading shared by the efficiency pages."

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Ixway.AccountsFixtures
  import IxwayWeb.ConnCase, only: [log_in_user: 2]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.AccessGrant
  alias Ixway.Execution
  alias Ixway.Operator.SettingsCache
  alias Ixway.Repo

  @endpoint IxwayWeb.Endpoint

  def project_access(%{conn: conn}) do
    {:ok, project} =
      Execution.create_project(%{
        name: "Efficiency visible",
        slug: "efficiency-visible-#{System.unique_integer([:positive])}"
      })

    {:ok, hidden} =
      Execution.create_project(%{
        name: "Efficiency secret project",
        slug: "efficiency-hidden-#{System.unique_integer([:positive])}"
      })

    user = user_fixture(%{role: "member", people_read: false, content_read: false})
    grant = Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})
    %{conn: log_in_user(conn, user), user: user, project: project, hidden: hidden, grant: grant}
  end

  def restore_narratives(_context) do
    key = "insights.individual_narratives"
    cached = :ets.lookup(SettingsCache.table(), key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    :ok
  end

  def open_live(conn, path) do
    case live(conn, path) do
      {:ok, view, _html} ->
        render_async(view, 5_000)
        {:ok, view, render(view)}

      other ->
        other
    end
  end
end
