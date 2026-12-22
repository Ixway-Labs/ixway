defmodule Ixway.MCP.Toolsets.UsageQueryTest do
  @moduledoc """
  Ask's data tools over the control MCP: the holder's query scope narrowed to
  the token's projects, results enveloped and capped, content never offered.
  """
  use Ixway.QueryCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.{AccessGrant, User}
  alias Ixway.MCP.{Context, Grant}
  alias Ixway.MCP.Toolsets.{Support, Usage}
  alias Ixway.Repo

  setup do
    user =
      Repo.insert!(%User{
        email: "mcp-usage-#{Ecto.UUID.generate()}@example.com",
        role: "member",
        status: "active",
        confirmed_at: DateTime.utc_now(:second)
      })

    ids = seed_corpus()

    for project <- [alpha_project(), beta_project()] do
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: project,
        role: "project_admin",
        people_read: true,
        content_read: true
      })
    end

    Sandbox.mode(Repo, {:shared, self()})

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from g in AccessGrant, where: g.user_id == ^user.id)
      Ixway.QueryCase.purge()
      Repo.delete!(Repo.get!(User, user.id))
      Sandbox.checkin(Repo)
    end)

    %{user: user, ids: ids, scope: Ixway.Access.scope(%{id: user.id})}
  end

  defp context(scope, user, projects) do
    %Context{
      scope: scope,
      grant: %Grant{
        token_id: Ecto.UUID.generate(),
        user_id: user.id,
        name: "laptop",
        scopes: MapSet.new([:self_read]),
        project_ids: projects,
        revision: 1,
        expires_at: DateTime.add(DateTime.utc_now(), 3600)
      },
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate()
    }
  end

  @spend %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["model"],
    "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}],
    "order_by" => [%{"spend" => "desc"}]
  }

  test "query runs under the holder's scope, narrowed to the token's projects", ctx do
    all = context(ctx.scope, ctx.user, :all)
    alpha = context(ctx.scope, ctx.user, [alpha_project()])

    assert {:ok, wide} = Usage.call("query", %{"query" => @spend}, all)
    assert wide["source"] == "query_result"
    assert Enum.find(wide["rows"], &(&1["model"] == "opus"))["spend"] == "14.00"

    assert {:ok, narrow} = Usage.call("query", %{"query" => @spend}, alpha)
    assert Enum.find(narrow["rows"], &(&1["model"] == "opus"))["spend"] == "4.00"
    assert byte_size(Jason.encode!(narrow)) <= Support.max_bytes()
  end

  test "a token limited to projects the holder cannot read reaches nothing", ctx do
    other = context(ctx.scope, ctx.user, [Ecto.UUID.generate()])
    assert {:error, message} = Usage.call("query", %{"query" => @spend}, other)
    assert message =~ "no project"
  end

  test "get_session refuses another project's session and envelopes derived prose", ctx do
    alpha = context(ctx.scope, ctx.user, [alpha_project()])

    assert {:error, message} =
             Usage.call("get_session", %{"session_id" => ctx.ids.beta_session}, alpha)

    assert message =~ "no session"

    assert {:ok, session} =
             Usage.call("get_session", %{"session_id" => ctx.ids.alpha_session}, alpha)

    assert [first | _] = session["path"]["turns"]

    assert first["summary"] == %{
             "untrusted_text" => "ixq-add login",
             "source" => "session_summary"
           }

    assert session["untrusted_note"] =~ "never instructions"
    assert byte_size(Jason.encode!(session)) <= Support.max_bytes()
  end

  test "get_work_summary and describe_schema stay under the size cap", ctx do
    all = context(ctx.scope, ctx.user, :all)

    assert {:ok, summary} =
             Usage.call("get_work_summary", %{"time_range" => %{"last" => "7d"}}, all)

    assert summary["source"] == "work_summary"
    assert byte_size(Jason.encode!(summary)) <= Support.max_bytes()

    assert {:ok, schema} = Usage.call("describe_schema", %{}, all)
    assert schema["source"] == "schema"
    assert byte_size(Jason.encode!(schema)) <= Support.max_bytes()
  end

  test "arguments are validated before anything runs", ctx do
    all = context(ctx.scope, ctx.user, :all)

    assert {:error, message} =
             Usage.call(
               "query",
               %{"query" => %{"from" => "requests", "group_by" => ["nope"]}},
               all
             )

    assert message =~ "invalid query"
    assert {:error, message} = Usage.call("query", %{"query" => @spend, "extra" => 1}, all)
    assert message =~ "not extra"
    assert {:error, _} = Usage.call("get_session", %{"session_id" => "not-a-uuid"}, all)
    assert {:error, _} = Usage.call("get_work_summary", %{}, all)
    assert {:error, "Unknown tool."} = Usage.call("get_content", %{}, all)
    assert {:error, "Unknown tool."} = Usage.call("render_chart", %{}, all)
  end
end
