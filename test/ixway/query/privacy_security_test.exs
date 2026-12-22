defmodule Ixway.Query.PrivacySecurityTest do
  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.{Access, AskContent, Repo, Workspace}
  alias Ixway.Accounts.{AccessGrant, User, UserToken}
  alias Ixway.Ask.Tools
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Operator.{Setting, Settings}
  import Ixway.SettingsFixtures, only: [preserve_settings: 1]

  setup do
    users =
      for role <- ["member", "member", "analyst", "project_admin"] do
        Repo.insert!(%User{
          email: "privacy-#{Ecto.UUID.generate()}@example.com",
          role: role,
          status: "active",
          confirmed_at: DateTime.utc_now(:second)
        })
        |> authenticated_fixture()
      end

    [owner, neighbor, analyst, reader] = users
    ids = seed_corpus(DateTime.utc_now(), %{alpha: owner.id, beta: neighbor.id})

    for {user, role, people, content} <- [
          {owner, "member", false, false},
          {neighbor, "member", false, false},
          {analyst, "analyst", false, false},
          {reader, "project_admin", true, true}
        ],
        project <- [alpha_project(), beta_project()] do
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: project,
        role: role,
        people_read: people,
        content_read: content,
        export_aggregate: true,
        export_content: true
      })
    end

    user_ids = Enum.map(users, & &1.id)

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from g in AccessGrant, where: g.user_id in ^user_ids)
      Ixway.QueryCase.purge()
      Repo.delete_all(from u in User, where: u.id in ^user_ids)
      Sandbox.checkin(Repo)
    end)

    %{owner: owner, neighbor: neighbor, analyst: analyst, reader: reader, ids: ids}
  end

  defp count_spec(where \\ %{}),
    do: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "where" => where,
      "aggregate" => [%{"count" => true}]
    }

  defp capture(request) do
    Repo.insert!(%RawCapture{
      gateway_request_id: request,
      method: "POST",
      path: "/v1/messages",
      request_body: ~s({"secret":"only this occurrence"}),
      inserted_at: DateTime.utc_now()
    })
  end

  test "personal request and capture reads never trust asserted identity or a neighbor's key",
       ctx do
    own = Access.scope(ctx.owner)
    other = Access.scope(ctx.neighbor)
    assert Workspace.request(own, ctx.ids.requests.r1).id == ctx.ids.requests.r1
    assert Workspace.request(other, ctx.ids.requests.r1) == nil
    assert Workspace.request(own, ctx.ids.requests.r5) == nil
    capture(ctx.ids.requests.r1)
    assert Workspace.capture(own, ctx.ids.requests.r1) == nil
    Repo.update!(Ecto.Changeset.change(ctx.owner, self_content: true))
    assert Workspace.capture(own, ctx.ids.requests.r1).request_body =~ "only this occurrence"
    assert Workspace.capture(other, ctx.ids.requests.r1) == nil
    assert Workspace.capture(own, ctx.ids.requests.r5) == nil
    Repo.update!(Ecto.Changeset.change(ctx.owner, status: "suspended"))
    assert Workspace.request(own, ctx.ids.requests.r1) == nil
    assert Workspace.capture(own, ctx.ids.requests.r1) == nil
  end

  test "human Ask content requires its own authorized captured occurrence even when bytes are shared",
       ctx do
    source = preserve_settings(["ask.include_content"])
    assert {:ok, _} = Settings.put("ask.include_content", true, nil, source)

    %{rows: [[hash]]} =
      Repo.query!(
        "SELECT result_block_hash FROM tool_calls WHERE id = $1",
        [Ecto.UUID.dump!(ctx.ids.tool_calls.ok)]
      )

    Repo.query!(
      "UPDATE content_blocks SET content = $2, content_omitted = false WHERE hash = $1",
      [hash, Jason.encode!(%{"type" => "text", "text" => "shared private bytes"})]
    )

    Repo.query!(
      "UPDATE tool_calls SET result_message_id = $2 WHERE id = $1",
      [Ecto.UUID.dump!(ctx.ids.tool_calls.ok), Ecto.UUID.dump!(ctx.ids.turns.t1)]
    )

    scope = Scope.for_user(ctx.reader) |> Scope.restrict([alpha_project()])
    ref = {:tool_call, ctx.ids.tool_calls.ok, :result}
    capture(ctx.ids.requests.r5)
    assert {:error, :not_found, _} = AskContent.read(scope, ref)
    proof = capture(ctx.ids.requests.r1)
    assert {:ok, %{blocks: [%{text: "shared private bytes"}]}, _} = AskContent.read(scope, ref)
    beta = Scope.for_user(ctx.reader) |> Scope.restrict([beta_project()])
    assert {:error, :not_found, _} = AskContent.read(beta, ref)
    Repo.delete!(proof)
    assert {:error, :not_found, _} = AskContent.read(scope, ref)
    capture(ctx.ids.requests.r1)

    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^ctx.reader.id),
      set: [content_read: false]
    )

    assert {:error, :not_found, _} = AskContent.read(scope, ref)
  end

  test "nested filters, grouping, sorting and joined fields cannot disclose hidden identities",
       ctx do
    scope = Scope.for_user(ctx.analyst)

    for field <- ["user", "id", "key", "principal", "session.user", "key.name"],
        where <- [
          %{field => %{"exists" => true}},
          %{"or" => [%{"model" => "opus"}, %{"not" => %{field => %{"exists" => true}}}]}
        ] do
      assert {:error, {:invalid, _}} = Query.run(count_spec(where), scope)
    end

    for field <- ["user", "key", "principal", "session.user"] do
      assert {:error, {:invalid, _}} =
               Query.run(Map.put(count_spec(), "group_by", [field]), scope)
    end

    assert {:error, {:invalid, _}} =
             Query.run(%{"from" => "requests", "order_by" => [%{"user" => "asc"}]}, scope)

    # A people grant does not expose descriptions or permit a hidden-content filter.
    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^ctx.analyst.id),
      set: [people_read: true]
    )

    {:ok, result} = Query.run(%{"from" => "tool_calls", "time_range" => %{"last" => "7d"}}, scope)
    refute Enum.any?(result.columns, &(&1.name in ["summary", "tool_name"]))

    assert {:error, {:invalid, _}} =
             Query.run(
               %{
                 "from" => "tool_calls",
                 "where" => %{
                   "or" => [%{"is_error" => true}, %{"summary" => %{"contains" => "private"}}]
                 }
               },
               scope
             )
  end

  test "mixed aggregate and personal grants retain each project's own population", ctx do
    Repo.update_all(
      from(g in AccessGrant,
        where: g.user_id == ^ctx.neighbor.id and g.project_id == ^alpha_project()
      ),
      set: [role: "analyst"]
    )

    scope = Scope.for_user(ctx.neighbor)
    assert {:ok, %{rows: [%{"count" => 5}]}} = Query.run(count_spec(), scope)
    own = Scope.restrict(scope, [beta_project()])
    assert {:ok, %{rows: [%{"count" => 1}]}} = Query.run(count_spec(), own)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^ctx.ids.requests.r5),
      set: [account_uuid: "u_1"]
    )

    assert {:ok, %{rows: [%{"count" => 1}]}} = Query.run(count_spec(), own)
    assert {:error, {:invalid, _}} = Query.run(%{"from" => "sessions"}, own)

    aggregate_description = Query.describe(scope)
    assert Enum.map(aggregate_description.entities, & &1.name) == [:requests, :spend]
    request_description = Enum.find(aggregate_description.entities, &(&1.name == :requests))
    refute Enum.any?(request_description.dimensions, &(&1.name in [:id, :user, :key, :principal]))

    # Discovery uses the aggregate grant even while another project is personal.
    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^ctx.neighbor.id),
      set: [people_read: true, content_read: true]
    )

    scope = Scope.for_user(ctx.neighbor)
    own = Scope.restrict(scope, [beta_project()])
    described = Query.describe(scope)
    assert :sessions in Enum.map(described.entities, & &1.name)
    assert :spend in Enum.map(described.entities, & &1.name)

    assert {:ok, %{rows: [%{"project" => "ixq-alpha"}]}} =
             Query.run(%{"from" => "sessions", "time_range" => %{"last" => "7d"}}, scope)

    assert Enum.map(Query.describe(own).entities, & &1.name) == [:requests, :keys]
  end

  test "scoped model and default spend explicitly refuse unprovable rollups while requests stay useful",
       ctx do
    for user <- [ctx.analyst, Repo.update!(Ecto.Changeset.change(ctx.reader, role: "operator"))],
        spec <- [
          %{"from" => "spend", "aggregate" => [%{"sum" => "cost_usd"}]},
          %{"from" => "spend", "group_by" => ["model"], "aggregate" => [%{"sum" => "cost_usd"}]}
        ] do
      assert {:error, {:invalid, problems}} = Query.run(spec, Scope.for_user(user))
      assert Enum.any?(problems, &String.contains?(&1.message, "Use requests"))
    end

    scope = Scope.for_user(ctx.analyst) |> Scope.restrict([alpha_project()])

    assert {:ok, %{rows: rows}} =
             Query.run(
               %{
                 "from" => "requests",
                 "group_by" => ["model"],
                 "aggregate" => [%{"sum" => "cost_usd"}]
               },
               scope
             )

    assert Enum.find(rows, &(&1["model"] == "opus"))["sum_cost_usd"] == "4.00"

    assert {:ok, %{rows: [%{"project" => "ixq-alpha", "sum_cost_usd" => "4.00"}]}} =
             Query.run(
               %{
                 "from" => "spend",
                 "group_by" => ["project"],
                 "aggregate" => [%{"sum" => "cost_usd"}]
               },
               scope
             )
  end

  test "revocation after real SQL execution prevents result delivery", ctx do
    scope = Scope.for_user(ctx.analyst)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :query, :run],
        fn _, _, metadata, user_id ->
          if metadata.outcome == :ok do
            Repo.update_all(from(u in User, where: u.id == ^user_id), set: [status: "suspended"])
          end
        end,
        ctx.analyst.id
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert {:error, {:invalid, problems}} = Query.run(count_spec(), scope)
    assert Enum.any?(problems, &String.contains?(&1.message, "access changed"))
  end

  test "removing the source session denies a still-active person's scope", ctx do
    scope = Scope.for_user(ctx.reader)
    Repo.delete_all(from t in UserToken, where: t.id == ^ctx.reader.auth_session_id)
    refute Scope.current_read?(scope)
    assert {:error, {:invalid, _}} = Query.run(count_spec(), scope)
  end

  test "retained chart data, page context and schema tools refuse a revoked question scope",
       ctx do
    scope = Scope.for_user(ctx.analyst)

    {:ok, result} =
      Query.run(
        %{"from" => "requests", "group_by" => ["model"], "aggregate" => [%{"sum" => "cost_usd"}]},
        scope
      )

    opts = %{
      scope: scope,
      row_cap: 200,
      now: DateTime.utc_now(),
      results: %{result.result_id => result},
      page_context: %{private: "retained context"}
    }

    Repo.update!(Ecto.Changeset.change(ctx.analyst, status: "suspended"))

    for {tool, args} <- [
          {:render_chart,
           %{
             "result_id" => result.result_id,
             "type" => "table",
             "x" => "model",
             "y" => "sum_cost_usd"
           }},
          {:page_context, %{}},
          {:describe_schema, %{}}
        ] do
      assert {:error, "Your access changed. Start a new question.", %{ok: false}} =
               Tools.execute(tool, args, opts)
    end
  end

  test "content authority revoked at the occurrence SQL delivery boundary releases no bytes",
       ctx do
    %{rows: [[hash]]} =
      Repo.query!(
        "SELECT result_block_hash FROM tool_calls WHERE id = $1",
        [Ecto.UUID.dump!(ctx.ids.tool_calls.ok)]
      )

    Repo.query!(
      "UPDATE content_blocks SET content = $2, content_omitted = false WHERE hash = $1",
      [hash, Jason.encode!(%{"type" => "text", "text" => "must stay private"})]
    )

    Repo.query!(
      "UPDATE tool_calls SET result_message_id = $2 WHERE id = $1",
      [Ecto.UUID.dump!(ctx.ids.tool_calls.ok), Ecto.UUID.dump!(ctx.ids.turns.t1)]
    )

    capture(ctx.ids.requests.r1)
    scope = Scope.for_user(ctx.reader)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:ixway, :query, :run],
        fn _, _, metadata, user_id ->
          if metadata.entity == :requests and metadata.outcome == :ok do
            Repo.update_all(from(g in AccessGrant, where: g.user_id == ^user_id),
              set: [content_read: false]
            )
          end
        end,
        ctx.reader.id
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :not_found, _} =
             AskContent.read(scope, {:tool_call, ctx.ids.tool_calls.ok, :result})
  end

  test "reordered checked privacy publications cannot restore withdrawn summary visibility",
       ctx do
    key = "query.prose_visible"
    source = preserve_settings([key])
    owner = Repo.update!(Ecto.Changeset.change(ctx.reader, role: "owner"))
    caller = Access.scope(owner)
    revision = Settings.revision(key)

    assert :done ==
             Ixway.Commands.run(
               caller,
               &Access.allowed?(&1, :operator_manage),
               fn ->
                 Ixway.Commands.after_commit(fn ->
                   assert {:ok, _} =
                            Settings.put_checked(caller, key, false, revision + 1, source)
                 end)

                 assert {:ok, _} = Settings.put_checked(caller, key, true, revision, source)
                 :done
               end,
               fn -> :refused end
             )

    assert Repo.get!(Setting, key).value == %{"value" => false}
    refute Settings.value!(key)
    scope = Scope.for_user(owner) |> Scope.restrict([alpha_project()])
    assert {:ok, result} = Query.run(%{"from" => "turns"}, scope)
    refute Enum.any?(result.columns, &(&1.name == "summary"))
    refute Enum.any?(result.rows, &is_binary(&1["summary"]))
  end

  for {key, initial, withdrawn} <- [
        {"query.prose_visible", true, false},
        {"insights.individual_level", true, false},
        {"insights.min_group_size", 1, 3},
        {"insights.individual_narratives", true, false},
        {"query.enabled", true, false}
      ] do
    @policy_key key
    @initial initial
    @withdrawn withdrawn
    test "withdrawn #{@policy_key} at real SQL delivery rejects the old result", ctx do
      keys =
        ~w(query.prose_visible insights.individual_level insights.min_group_size insights.individual_narratives query.enabled)

      source = preserve_settings(keys)

      for {key, value} <- Enum.zip(keys, [true, true, 1, true, true]),
          do: assert({:ok, _} = Settings.put(key, value, nil, source))

      spec = policy_spec(@policy_key, ctx.ids.principals.ada)
      scope = Scope.for_user(ctx.reader)
      assert {:ok, result} = Query.run(spec, scope)
      assert result.rows != []

      if @policy_key in ["query.prose_visible", "insights.individual_narratives"],
        do: assert(Enum.any?(result.rows, &is_binary(&1["summary"])))

      handler = {__MODULE__, make_ref()}
      owner = self()

      :ok =
        :telemetry.attach(
          handler,
          [:ixway, :query, :run],
          fn _, _, metadata, _ ->
            if metadata.outcome == :ok do
              # Persist without publishing: delivery must not trust the old ETS value.
              assert {:ok, _} = Settings.persist(@policy_key, @withdrawn, nil, source)
              send(owner, :policy_withdrawn)
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      assert {:error, {:invalid, problems}} = Query.run(spec, scope)
      assert_received :policy_withdrawn
      assert Enum.any?(problems, &String.contains?(&1.message, "access changed"))
      assert Settings.value!(@policy_key) == @initial
      assert Settings.current_values([@policy_key])[@policy_key] == @withdrawn
    end
  end

  test "personal and aggregate retained tools reject changed policy and still work before withdrawal",
       ctx do
    key = "query.prose_visible"
    source = preserve_settings([key])

    for user <- [ctx.owner, ctx.analyst, ctx.reader] do
      assert {:ok, _} = Settings.put(key, true, nil, source)
      scope = Scope.for_user(user)
      assert {:ok, result} = Query.run(count_spec(), scope)

      opts = %{
        scope: scope,
        row_cap: 200,
        now: DateTime.utc_now(),
        results: %{result.result_id => result},
        page_context: %{private: "retained"}
      }

      assert {:ok, %{private: "retained"}, _} = Tools.execute(:page_context, %{}, opts)
      assert {:ok, _, _} = Tools.execute(:describe_schema, %{}, opts)
      assert {:ok, _} = Settings.persist(key, false, nil, source)

      for {tool, args} <- [
            {:page_context, %{}},
            {:describe_schema, %{}},
            {:render_chart,
             %{"result_id" => result.result_id, "type" => "table", "x" => "count", "y" => "count"}}
          ] do
        assert {:error, "Your access changed. Start a new question.", %{ok: false}} =
                 Tools.execute(tool, args, opts)
      end
    end
  end

  test "new questions cannot use stale cache consent to read actual captured tool output", ctx do
    keys = ~w(ask.include_content query.prose_visible)
    source = preserve_settings(keys)
    for key <- keys, do: assert({:ok, _} = Settings.put(key, true, nil, source))

    %{rows: [[hash]]} =
      Repo.query!(
        "SELECT result_block_hash FROM tool_calls WHERE id = $1",
        [Ecto.UUID.dump!(ctx.ids.tool_calls.ok)]
      )

    Repo.query!(
      "UPDATE content_blocks SET content = $2, content_omitted = false WHERE hash = $1",
      [hash, Jason.encode!(%{"type" => "text", "text" => "private stored result"})]
    )

    Repo.query!(
      "UPDATE tool_calls SET result_message_id = $2 WHERE id = $1",
      [Ecto.UUID.dump!(ctx.ids.tool_calls.ok), Ecto.UUID.dump!(ctx.ids.turns.t1)]
    )

    capture(ctx.ids.requests.r1)
    args = %{"entity" => "tool_calls", "id" => ctx.ids.tool_calls.ok, "part" => "result"}
    opts = %{scope: Scope.for_user(ctx.reader), now: DateTime.utc_now(), row_cap: 200}

    assert {:ok, %{blocks: [%{text: "private stored result"}]}, _} =
             Tools.execute(:get_content, args, opts)

    for key <- keys do
      assert {:ok, _} = Settings.persist(key, false, nil, source)
      assert Settings.value!(key)
      # Start afresh after withdrawal: the old cache still says true, while
      # the new authoritative scope is valid and stable under the false policy.
      opts = %{opts | scope: Scope.for_user(ctx.reader)}
      assert Scope.current_read?(opts.scope)
      assert {:error, message, %{ok: false}} = Tools.execute(:get_content, args, opts)
      assert message =~ "stored content is not available"
      assert {:ok, _} = Settings.put(key, true, nil, source)
    end
  end

  defp policy_spec(key, _principal)
       when key in ["insights.individual_level", "insights.min_group_size"],
       do: Map.put(count_spec(), "group_by", ["principal"])

  defp policy_spec("insights.individual_narratives", principal),
    do: %{
      "from" => "turns",
      "where" => %{"session.principal" => principal},
      "time_range" => %{"last" => "7d"}
    }

  defp policy_spec("query.prose_visible", _principal),
    do: %{"from" => "turns", "time_range" => %{"last" => "7d"}}

  defp policy_spec(_key, _principal), do: count_spec()
end
