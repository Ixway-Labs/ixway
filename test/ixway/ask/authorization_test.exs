defmodule Ixway.Ask.AuthorizationTest do
  use Ixway.QueryCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures, only: [authenticated_fixture: 1]
  import Ixway.SettingsFixtures, only: [preserve_settings: 1]
  alias Ecto.Adapters.SQL.Sandbox
  alias Ixway.Accounts.{AccessGrant, User, UserToken}
  alias Ixway.Ask.Loop
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Repo
  alias Lemieux.Providers.Scripted

  setup do
    user =
      Repo.insert!(%User{
        email: "ask-auth-#{Ecto.UUID.generate()}@example.com",
        role: "project_admin",
        status: "active",
        confirmed_at: DateTime.utc_now(:second)
      })
      |> authenticated_fixture()

    seed_corpus()

    grant =
      Repo.insert!(%AccessGrant{
        user_id: user.id,
        project_id: alpha_project(),
        role: "project_admin",
        people_read: true,
        content_read: true
      })

    Sandbox.mode(Repo, {:shared, self()})

    on_exit(fn ->
      Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from g in AccessGrant, where: g.user_id == ^user.id)
      Ixway.QueryCase.purge()
      Repo.delete!(Repo.get!(User, user.id))
      Sandbox.checkin(Repo)
    end)

    %{user: user, grant: grant}
  end

  defp run(user, provider, opts) do
    config = %{
      model: "ask-auth-stub",
      backend_id: "stub",
      mode: Keyword.get(opts, :mode, :tools),
      include_content: false,
      limits: %{max_cost_usd: 5.0, max_tool_calls: 8, max_iterations: 12, result_row_cap: 200}
    }

    Loop.run("Describe permitted activity",
      config: config,
      provider: provider,
      scope: Scope.for_user(user),
      record: false,
      emit: Keyword.get(opts, :emit, fn _ -> :ok end),
      provider_retry: Keyword.get(opts, :provider_retry, false)
    )
  end

  test "revocation between a sensitive tool result and the next model turn stops upstream disclosure",
       ctx do
    query = %{"from" => "sessions", "time_range" => %{"last" => "7d"}}

    for change <- [:session, :content, :project, :suspension] do
      # Each scenario begins with independent valid source session and grants.
      Repo.update!(Ecto.Changeset.change(Repo.get!(User, ctx.user.id), status: "active"))
      grant = Repo.get!(AccessGrant, ctx.grant.id)
      Repo.update!(Ecto.Changeset.change(grant, content_read: true, expires_at: nil))
      user = Repo.get!(User, ctx.user.id) |> authenticated_fixture()

      provider =
        Scripted.new([
          Scripted.tool_call("read", "run_query", %{"query" => query}),
          Scripted.complete("should never be requested")
        ])

      emit = fn
        {:tool_result, %{name: "run_query", ok: true}} ->
          case change do
            :session ->
              Repo.delete_all(from t in UserToken, where: t.id == ^user.auth_session_id)

            :content ->
              Repo.update!(
                Ecto.Changeset.change(Repo.get!(AccessGrant, grant.id), content_read: false)
              )

            :project ->
              Repo.update!(
                Ecto.Changeset.change(Repo.get!(AccessGrant, grant.id),
                  expires_at: DateTime.add(DateTime.utc_now(:second), -1, :second)
                )
              )

            :suspension ->
              Repo.update!(Ecto.Changeset.change(Repo.get!(User, user.id), status: "suspended"))
          end

        _ ->
          :ok
      end

      outcome = run(user, provider, emit: emit)
      assert length(Scripted.requests(provider)) == 1, inspect(change)
      assert outcome.outcome == "refused"
      assert outcome.answer == ""
      assert outcome.results == %{}
      assert outcome.tool_calls == []
    end
  end

  test "a docs read does not carry a question past a revoked session", ctx do
    provider =
      Scripted.new([
        Scripted.tool_call("docs", "read_docs", %{"section" => "intelligence#ask"}),
        Scripted.complete("should never be requested")
      ])

    emit = fn
      {:tool_result, %{name: "read_docs", ok: true}} ->
        Repo.delete_all(from t in UserToken, where: t.id == ^ctx.user.auth_session_id)

      _ ->
        :ok
    end

    outcome = run(ctx.user, provider, emit: emit)
    assert length(Scripted.requests(provider)) == 1
    assert outcome.outcome == "refused"
    assert outcome.answer == ""
    assert outcome.tool_calls == []
    assert outcome.grounding == nil
  end

  test "a revoked human session cannot dispatch a provider retry", ctx do
    provider =
      Scripted.new([
        fn _request ->
          Repo.delete_all(from t in UserToken, where: t.id == ^ctx.user.auth_session_id)
          Scripted.http_error(503)
        end,
        Scripted.complete("retry must not run")
      ])

    outcome =
      run(ctx.user, provider, provider_retry: [base_delay_ms: 1])

    assert length(Scripted.requests(provider)) == 1
    assert outcome.outcome == "refused"
  end

  test "withdrawn prose policy stops retransmission of already collected summaries", ctx do
    query = %{"from" => "sessions", "time_range" => %{"last" => "7d"}}

    provider =
      Scripted.new([
        Scripted.tool_call("read", "run_query", %{"query" => query}),
        Scripted.complete("must not receive the summary")
      ])

    previous = System.get_env("IXWAY_QUERY_PROSE_VISIBLE")
    System.put_env("IXWAY_QUERY_PROSE_VISIBLE", "true")

    on_exit(fn ->
      if previous,
        do: System.put_env("IXWAY_QUERY_PROSE_VISIBLE", previous),
        else: System.delete_env("IXWAY_QUERY_PROSE_VISIBLE")

      :ets.delete(SettingsCache.table(), "query.prose_visible")
    end)

    outcome =
      run(ctx.user, provider,
        emit: fn
          {:tool_result, %{name: "run_query", ok: true}} ->
            System.put_env("IXWAY_QUERY_PROSE_VISIBLE", "false")

          _ ->
            :ok
        end
      )

    assert length(Scripted.requests(provider)) == 1
    assert outcome.outcome == "refused"
  end

  test "single-query and auto fallback prompts describe only the caller's permitted schema",
       ctx do
    Repo.update!(
      Ecto.Changeset.change(ctx.grant, role: "analyst", people_read: false, content_read: false)
    )

    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "private-topology-sentinel",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["private-model"],
          priority: 1
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    query = Jason.encode!(%{"from" => "requests", "aggregate" => [%{"count" => true}]})

    for {mode, script} <- [
          {:single_query, [Scripted.complete(query)]},
          {:auto,
           [
             Scripted.complete("No tool"),
             Scripted.complete("Still no tool"),
             Scripted.complete(query)
           ]}
        ] do
      provider = Scripted.new(script)
      outcome = run(ctx.user, provider, mode: mode)
      assert outcome.outcome == "answered"
      prompts = Scripted.requests(provider) |> Enum.map(& &1.system)
      single = Enum.find(prompts, &String.contains?(&1, "## The query object"))
      assert single
      refute single =~ "private-topology-sentinel"
      refute single =~ "### principals"
      refute single =~ "### sessions"
      refute single =~ "summary (prose)"
      assert single =~ "### requests"
    end
  end

  test "missed privacy notifications stop the next outbound model request carrying summaries",
       ctx do
    keys =
      ~w(query.prose_visible insights.individual_level insights.min_group_size insights.individual_narratives ask.include_content)

    source = preserve_settings(keys)

    for {key, value} <- Enum.zip(keys, [true, true, 1, true, true]),
        do: assert({:ok, _} = Settings.put(key, value, nil, source))

    query = %{"from" => "turns", "time_range" => %{"last" => "7d"}}

    provider =
      Scripted.new([
        Scripted.tool_call("read", "run_query", %{"query" => query}),
        Scripted.complete("permitted follow-up")
      ])

    assert run(ctx.user, provider, []).outcome == "answered"
    assert length(Scripted.requests(provider)) == 2

    for {key, revoked} <- [
          {"query.prose_visible", false},
          {"insights.individual_level", false},
          {"insights.min_group_size", 3},
          {"insights.individual_narratives", false},
          {"ask.include_content", false}
        ] do
      provider =
        Scripted.new([
          Scripted.tool_call("read", "run_query", %{"query" => query}),
          Scripted.complete("must never receive the prior result")
        ])

      emit = fn
        {:tool_result, %{name: "run_query", ok: true}} ->
          assert {:ok, _} = Settings.persist(key, revoked, nil, source)
          assert Settings.value!(key) != revoked

        _ ->
          :ok
      end

      outcome = run(ctx.user, provider, emit: emit)
      assert length(Scripted.requests(provider)) == 1, key
      assert outcome.outcome == "refused", key
      assert outcome.answer == ""
      assert outcome.results == %{}
      assert outcome.tool_calls == []
      original = if key == "insights.min_group_size", do: 1, else: true
      assert {:ok, _} = Settings.put(key, original, nil, source)
    end
  end

  test "mixed member and reporting projects remain discoverable in the actual Ask prompt", ctx do
    Repo.insert!(%AccessGrant{
      user_id: ctx.user.id,
      project_id: beta_project(),
      role: "member",
      people_read: true,
      content_read: true
    })

    query = Jason.encode!(%{"from" => "sessions", "time_range" => %{"last" => "7d"}})
    provider = Scripted.new([Scripted.complete(query)])
    outcome = run(ctx.user, provider, mode: :single_query)
    assert outcome.outcome == "answered"
    assert [%{system: prompt}] = Scripted.requests(provider)
    assert prompt =~ "### sessions"

    assert Enum.all?(outcome.results, fn {_id, result} ->
             Enum.all?(result.rows, &(&1["project"] == "ixq-alpha"))
           end)
  end
end
