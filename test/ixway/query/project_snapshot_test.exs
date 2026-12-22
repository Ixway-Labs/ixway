defmodule Ixway.Query.ProjectSnapshotTest do
  use Ixway.QueryCase, async: false

  alias Ixway.Observe.{Identity, RequestRecord, Session}
  alias Ixway.{Org, Repo}

  setup do
    now = DateTime.utc_now()
    Map.put(seed_corpus(now), :now, now)
  end

  test "historical requests and sessions stay in their occurrence project after legacy key transfers",
       ctx do
    {:ok, alpha_person} =
      Org.create_principal(%{
        project_id: alpha_project(),
        kind: "human",
        display_name: "ixq-Old source"
      })

    {:ok, beta_person} =
      Org.create_principal(%{
        project_id: beta_project(),
        kind: "human",
        display_name: "ixq-New source"
      })

    for principal <- [alpha_person, beta_person] do
      {:ok, _} =
        Org.claim_identity(%{
          principal_id: principal.id,
          kind: "asserted_user",
          value: "ixq-transfer-user"
        })
    end

    session = legacy_session(ctx)
    request = occurrence(ctx, alpha_project(), session.id)

    assert {:ok, %{rows: [row]}} =
             Query.run(
               %{
                 "from" => "requests",
                 "time_range" => %{"last" => "7d"},
                 "where" => %{"id" => request.id}
               },
               scoped(alpha_project())
             )

    assert row["project"] == "ixq-alpha"
    assert row["principal"] == alpha_person.id
    assert count("requests", beta_project(), %{"id" => request.id}) == 0

    assert {:ok, %{rows: [row]}} =
             Query.run(
               %{
                 "from" => "sessions",
                 "time_range" => %{"last" => "7d"},
                 "where" => %{"id" => session.id}
               },
               scoped(alpha_project())
             )

    assert row["project"] == "ixq-alpha"
    assert row["principal"] == alpha_person.id
    assert count("sessions", beta_project(), %{"id" => session.id}) == 0
  end

  test "mixed historical sessions do not disclose derived records into either project", ctx do
    # The key currently belongs to Beta. Its older Alpha occurrence shares
    # a session with retained Beta history, so the session cannot be assigned.
    legacy = occurrence(ctx, alpha_project(), ctx.beta_session)

    for project <- [alpha_project(), beta_project()],
        entity <- ["sessions", "agents", "turns"] do
      where =
        if entity == "sessions",
          do: %{"id" => ctx.beta_session},
          else: %{"session" => ctx.beta_session}

      assert count(entity, project, where) == 0
    end

    Repo.delete!(legacy)
    # Pruning a conflicting occurrence cannot establish ownership of prose
    # that was derived while the session crossed project boundaries.
    assert count("sessions", beta_project(), %{"id" => ctx.beta_session}) == 0
    Identity.recount(ctx.beta_session)
    original = Repo.get!(RequestRecord, ctx.requests.r5)
    Repo.update!(Ecto.Changeset.change(original, derived_session_id: nil))
    Repo.update!(Ecto.Changeset.change(original, derived_session_id: ctx.beta_session))
    assert count("sessions", beta_project(), %{"id" => ctx.beta_session}) == 0

    # Alpha's own session also becomes mixed. Its tool-call summaries and
    # work-product prose must not follow the key or an opening request alone.
    occurrence(ctx, beta_project(), ctx.alpha_session)

    for entity <- ["tool_calls", "work_products"] do
      assert count(entity, alpha_project(), %{"session" => ctx.alpha_session}) == 0
      assert count(entity, beta_project(), %{"session" => ctx.alpha_session}) == 0
    end
  end

  test "key rollups use complete occurrence evidence and withhold mixed or pruned buckets", ctx do
    session = legacy_session(ctx)
    occurrence(ctx, alpha_project(), session.id)
    bucket = ctx.now |> DateTime.truncate(:second) |> then(&%{&1 | minute: 0, second: 0})

    Repo.insert_all("spend_rollups", [
      %{
        bucket_start: DateTime.to_naive(bucket),
        dimension: "key",
        dimension_value: ctx.beta_key,
        requests: 1,
        cost_usd: Decimal.new("10.00"),
        last_inserted_at: DateTime.to_naive(ctx.now)
      }
    ])

    spec = %{
      "from" => "spend",
      "time_range" => %{"last" => "7d"},
      "where" => %{"key" => "ixq-batch"},
      "group_by" => ["project"],
      "aggregate" => [%{"sum" => "cost_usd"}]
    }

    assert {:ok, %{rows: [%{"project" => "ixq-alpha", "sum_cost_usd" => "10.00"}]}} =
             Query.run(spec, scoped(alpha_project()))

    assert {:ok, %{rows: []}} = Query.run(spec, scoped(beta_project()))

    mixed = occurrence(ctx, beta_project(), session.id)

    Repo.query!(
      "UPDATE spend_rollups SET requests = 2, cost_usd = 20 WHERE dimension = 'key' AND dimension_value = $1",
      [ctx.beta_key]
    )

    for project <- [alpha_project(), beta_project()] do
      assert {:ok, %{rows: []}} = Query.run(spec, scoped(project))
    end

    Repo.delete!(mixed)
    # A surviving subset cannot prove the complete historical bucket's scope.
    assert {:ok, %{rows: []}} = Query.run(spec, scoped(alpha_project()))
  end

  test "unknown occurrence projects fail closed for derived session ownership", ctx do
    occurrence(ctx, nil, ctx.alpha_session)
    assert count("sessions", alpha_project(), %{"id" => ctx.alpha_session}) == 0
    assert count("agents", alpha_project(), %{"session" => ctx.alpha_session}) == 0
  end

  defp scoped(project), do: %{Scope.universal() | projects: [project]}

  defp count(entity, project, where) do
    assert {:ok, %{rows: [%{"count" => count}]}} =
             Query.run(
               %{
                 "from" => entity,
                 "time_range" => %{"last" => "7d"},
                 "where" => where,
                 "aggregate" => [%{"count" => true}]
               },
               scoped(project)
             )

    count
  end

  defp legacy_session(ctx) do
    Repo.insert!(%Session{
      id: Ecto.UUID.generate(),
      virtual_key_id: ctx.beta_key,
      source: "ixq-test",
      asserted_user: "ixq-transfer-user",
      started_at: ctx.now,
      last_seen_at: ctx.now,
      request_count: 1
    })
  end

  defp occurrence(ctx, project, session) do
    original = Repo.get!(RequestRecord, ctx.requests.r5)

    Repo.insert!(%{
      original
      | id: Ecto.UUID.generate(),
        project_id: project,
        derived_session_id: session,
        asserted_user: "ixq-transfer-user",
        account_uuid: nil,
        requested_at: ctx.now,
        first_byte_at: ctx.now,
        completed_at: ctx.now,
        inserted_at: ctx.now,
        chain_seq: System.unique_integer([:positive]),
        idempotency_key: :crypto.strong_rand_bytes(16),
        row_hash: :crypto.strong_rand_bytes(32)
    })
  end
end
