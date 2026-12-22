defmodule IxwayWeb.CloudAgentLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.CloudAgents
  alias Ixway.CloudAgents.{Client, Connection, Run}
  alias Ixway.Repo

  @repo "https://github.com/fixture/sandbox"

  setup %{conn: conn} do
    before = Application.get_env(:ixway, Client)
    Application.put_env(:ixway, Client, plug: &Req.Test.call(&1, __MODULE__))

    on_exit(fn ->
      if before,
        do: Application.put_env(:ixway, Client, before),
        else: Application.delete_env(:ixway, Client)
    end)

    owner = user_fixture(%{role: "owner"})
    project = Ixway.MyUsageFixtures.project()

    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/v1/me" -> Req.Test.json(conn, %{userId: 3})
        "/v1/models" -> Req.Test.json(conn, %{items: [%{id: "fixture-model"}]})
        "/v1/repositories" -> Req.Test.json(conn, %{items: [%{url: @repo}]})
      end
    end)

    {:ok, _} =
      CloudAgents.configure(Scope.for_user(owner), %{
        "project_id" => project.id,
        "repository" => @repo,
        "starting_ref" => String.duplicate("a", 40),
        "model" => "fixture-model",
        "credential" => "test-user-credential",
        "approved" => true
      })

    %{conn: log_in_user(conn, owner), connection: Repo.one!(Connection)}
  end

  test "runs read through the shared status badge, a worded reason and one time", ctx do
    run = fn state, reason ->
      Repo.insert!(%Run{
        id: Ecto.UUID.generate(),
        connection_id: ctx.connection.id,
        connection_revision: ctx.connection.revision,
        state: state,
        reason: reason
      })
    end

    run.("refused", "provider_refused")
    run.("unknown", "remote_unconfirmed")

    {:ok, view, html} = live(ctx.conn, ~p"/me/jobs/cloud-agent")

    assert has_element?(view, "h1", "Cloud agent pilot")
    assert html =~ "1 run" or html =~ "2 runs"
    assert html =~ ~r/2 runs.*read/s
    assert has_element?(view, "#cloud-agent-runs [data-kind=job][data-status=refused]", "Refused")

    assert has_element?(
             view,
             "#cloud-agent-runs [data-kind=job][data-status=interrupted]",
             "Interrupted"
           )

    assert has_element?(view, "#cloud-agent-runs", "Grok Build refused the run.")
    assert has_element?(view, "#cloud-agent-runs", "Check it there directly.")
    assert has_element?(view, "#cloud-agent-runs time[data-local-time]")
    refute render(view) =~ "provider refused"
  end

  test "the product name is written Ixway", ctx do
    {:ok, _view, html} = live(ctx.conn, ~p"/me/jobs/cloud-agent")
    assert html =~ "Revoke Ixway access"
    refute html =~ "Revoke ixway"
  end
end
