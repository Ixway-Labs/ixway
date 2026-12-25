defmodule Ixway.Accounts.DataExportTest do
  use Ixway.DataCase, async: false

  alias Ixway.Access
  alias Ixway.Accounts.{AccessAudit, AccessGrant, DataExport, ExternalIdentity, Scope, UserToken}
  alias Ixway.AccountsFixtures
  alias Ixway.Billing.Authority
  alias Ixway.BillingFixtures
  alias Ixway.Gateway.BillingPolicy
  alias Ixway.Repo

  setup do
    user = AccountsFixtures.user_fixture(%{role: "member"})
    other = AccountsFixtures.user_fixture(%{role: "member"})
    %{user: user, other: other, scope: Scope.for_user(user)}
  end

  test "the account export includes only the reader's Intelligence invitation preference", f do
    {:ok, _other} = Ixway.Accounts.dismiss_intelligence_invitation(f.other)

    for {user, expected} <- [{f.user, false}, {f.other, true}] do
      scope = Scope.for_user(user)
      {:ok, snapshot} = DataExport.prepare(scope)
      {:ok, page} = DataExport.page(scope, snapshot.id, 1)
      assert [account] = for(%{"category" => "account", "data" => data} <- page.records, do: data)
      assert account["id"] == user.id
      assert Map.fetch!(account, "intelligence_invitation_dismissed") == expected
    end
  end

  test "only the owner's passkey names and dates accompany their device record IDs", f do
    device = AccountsFixtures.passkey_fixture(f.user, "Laptop")
    AccountsFixtures.passkey_fixture(f.other, "Another person's laptop")

    {:ok, snapshot} = DataExport.prepare(f.scope)
    {:ok, page} = DataExport.page(f.scope, snapshot.id, 1)
    assert [data] = for(%{"category" => "passkey", "data" => data} <- page.records, do: data)
    assert data["id"] == device.id
    assert data["name"] == "Laptop"
    assert data["inserted_at"]
    assert is_nil(data["last_used_at"])
    assert Enum.sort(Map.keys(data)) == ~w(id inserted_at last_used_at name)
  end

  test "browser session activity and policy data stay in authentication records", f do
    for user <- [f.user, f.other] do
      token = Ixway.Accounts.generate_user_session_token(user)

      assert %{active_at: %DateTime{}, idle_timeout_minutes: 60, idle_policy_revision: revision} =
               Repo.get_by!(UserToken, token: token)

      assert is_integer(revision)
    end

    {:ok, snapshot} = DataExport.prepare(f.scope)
    {:ok, page} = DataExport.page(f.scope, snapshot.id, 1)
    records = Jason.encode!(page.records)

    for field <- ~w(active_at idle_timeout_minutes idle_policy_revision) do
      refute records =~ field
    end
  end

  test "every table with a foreign key to accounts has a privacy disposition" do
    rows =
      Repo.query!("""
      SELECT DISTINCT conrelid::regclass::text FROM pg_constraint
      WHERE contype='f' AND confrelid='users'::regclass
      """).rows

    catalog = DataExport.inventory().store_treatment |> Map.values() |> List.flatten()
    assert MapSet.difference(MapSet.new(rows, &hd/1), MapSet.new(catalog)) == MapSet.new()
    assert length(catalog) == MapSet.size(MapSet.new(catalog))
  end

  # Text actor references are invisible to the foreign-key check above, and
  # column names do not say whose ID a text holds. Drive every writer of
  # `user:<id>`, then sweep every text and JSON column for the reference.
  @user_reference_writers ~w(lib/ixway/billing/authority.ex lib/ixway_web/news_resolver.ex)
  @news_reader_tables ~w(tayori_dismissals tayori_reactions tayori_reads tayori_views)

  test "every table storing a user:<id> reference has a privacy disposition", f do
    writers =
      for path <- Path.wildcard("lib/**/*.{ex,heex}"), File.read!(path) =~ ~s("user:), do: path

    assert Enum.sort(writers) == @user_reference_writers,
           "drive each new writer of user:<id> references in this test"

    BillingFixtures.setup_authority(nil)
    actor = Authority.user(f.user.id)

    BillingFixtures.activate(
      BillingPolicy.scope(nil),
      "tariff",
      BillingFixtures.tariff("3"),
      actor
    )

    reader = news_reader(f.user)
    assert reader.id == actor
    drive_news_writers(reader, f.user)

    found =
      for [table, condition] <-
            Repo.query!("""
            SELECT c.oid::regclass::text, string_agg(format('strpos(%I::text, $1) > 0', a.attname), ' OR ')
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
            WHERE c.relkind IN ('r', 'p') AND NOT c.relispartition
              AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
              AND a.atttypid = ANY('{text,varchar,bpchar,json,jsonb,text[],varchar[]}'::regtype[])
            GROUP BY c.oid
            """).rows,
          Repo.query!("SELECT EXISTS (SELECT FROM #{table} WHERE #{condition})", [actor]).rows ==
            [[true]],
          do: table

    treatment = DataExport.inventory().store_treatment
    catalog = treatment |> Map.values() |> List.flatten()

    assert ["billing_documents", "billing_events", "tayori_entries" | @news_reader_tables] --
             found ==
             []

    assert found -- catalog == []
    assert @news_reader_tables -- treatment.erase_with_account == []
    assert treatment.remove_reference_with_account == ["tayori_entries"]
  end

  describe "product news reader records" do
    test "the export carries the person's own news activity, never another reader's", f do
      entry = drive_news_writers(news_reader(f.user), f.user)
      drive_news_writers(news_reader(f.other), f.other)

      {:ok, snapshot} = DataExport.prepare(f.scope)
      {:ok, page} = DataExport.page(f.scope, snapshot.id, 1)

      news =
        for %{"category" => "news_" <> kind, "data" => data} <- page.records, do: {kind, data}

      assert [{"read", read}] = for({"read", _} = row <- news, do: row)
      assert read["id"] == f.user.id
      assert Enum.sort(Map.keys(read)) == ~w(id seen_at)

      for kind <- ~w(dismissal reaction view) do
        assert [%{"entry_id" => id}] = for({^kind, data} <- news, do: data)
        assert id == entry.id
      end

      encoded = Jason.encode!(page.records)
      refute encoded =~ f.other.id
      refute encoded =~ "reader"

      inventory = DataExport.inventory()
      assert inventory.included.news_dismissal == ~w(id entry_id inserted_at)
    end

    test "deleting an account erases its news activity and its audience in targeted posts", f do
      owner = AccountsFixtures.user_fixture(%{role: "owner"})
      reader = news_reader(f.user)
      drive_news_writers(reader, f.user)
      kept = drive_news_writers(news_reader(f.other), f.other)

      {:ok, shared} =
        Ixway.News.publish(Scope.for_user(owner), %{
          "title" => "For two readers",
          "body" => "Shared.",
          "segments" => [reader.id, "user:#{f.other.id}"]
        })

      {:ok, only} =
        Ixway.News.publish(Scope.for_user(owner), %{
          "title" => "For one reader",
          "body" => "Only them.",
          "segments" => [reader.id]
        })

      Repo.delete!(f.user)

      for table <- @news_reader_tables do
        assert Repo.query!("SELECT count(*) FROM #{table} WHERE reader = $1", [reader.id]).rows ==
                 [[0]]

        assert Repo.query!("SELECT count(*) FROM #{table} WHERE reader = $1", [
                 "user:#{f.other.id}"
               ]).rows != [[0]],
               "#{table} kept another reader's rows"
      end

      assert Repo.get!(Tayori.Entry, shared.id).segments == ["user:#{f.other.id}"]
      # Removing the only audience must not make a private post everyone's.
      assert Repo.get!(Tayori.Entry, only.id).segments == ["user:erased"]
      assert Repo.get!(Tayori.Entry, kept.id).segments == []

      visible = Ixway.News.inbox(news_reader(owner), 50) |> Enum.map(& &1.id)
      refute only.id in visible
      refute shared.id in visible
      assert kept.id in visible
    end
  end

  defp news_reader(user),
    do: IxwayWeb.NewsResolver.resolve_reader(%{assigns: %{current_scope: Scope.for_user(user)}})

  # Every writer of a reader's `user:<id>` in product news. Ixway runs Tayori
  # with no extra features, so nothing in Ixway writes reactions or views yet;
  # their rows are inserted as the library would, so a later feature is covered.
  defp drive_news_writers(reader, user) do
    owner = AccountsFixtures.user_fixture(%{role: "owner"})

    {:ok, entry} =
      Ixway.News.publish(Scope.for_user(owner), %{"title" => "News #{user.id}", "body" => "News."})

    {:ok, _targeted} =
      Ixway.News.publish(Scope.for_user(owner), %{
        "title" => "Targeted #{user.id}",
        "body" => "For one account.",
        "segments" => ["user:#{user.id}"]
      })

    :ok = Tayori.mark_seen(reader)
    :ok = Ixway.News.dismiss(reader, entry.id)
    now = DateTime.utc_now()

    Repo.insert_all(Tayori.Reaction, [
      %{entry_id: entry.id, reader: reader.id, emoji: "🎉", inserted_at: now}
    ])

    Repo.insert_all(Tayori.View, [
      %{entry_id: entry.id, reader: reader.id, source: "panel", day: Date.utc_today(), count: 1}
    ])

    entry
  end

  test "a resumed snapshot contains every eligible row once, including tied timestamps", f do
    at = DateTime.utc_now(:second)

    rows =
      for _ <- 1..1_005 do
        %{
          id: Ecto.UUID.generate(),
          actor_type: "human",
          actor_id: f.user.id,
          action: "session.sign_in",
          outcome: "allowed",
          inserted_at: at,
          metadata: %{reason: "private audit details"},
          resource_id: "someone-elses-resource"
        }
      end

    Repo.insert_all(AccessAudit, rows)

    Repo.insert_all(AccessAudit, [
      %{hd(rows) | id: Ecto.UUID.generate(), actor_id: f.other.id, action: "other_account"},
      %{hd(rows) | id: Ecto.UUID.generate(), actor_type: "service", action: "other_actor"}
    ])

    Repo.insert!(%ExternalIdentity{
      user_id: f.user.id,
      directory_id: Ecto.UUID.generate(),
      issuer: "https://identity.example",
      subject: "public-subject-fixture",
      client_id: "client-field-excluded"
    })

    {:ok, snapshot} = DataExport.prepare(f.scope)
    assert snapshot.pages > 5
    Repo.update!(Ecto.Changeset.change(f.user, usage_analytics_opt_out: true))
    Repo.delete!(Repo.get!(AccessAudit, hd(rows).id))
    Repo.insert_all(AccessAudit, [%{hd(rows) | id: Ecto.UUID.generate(), action: "newer_event"}])
    assert {:ok, ^snapshot} = DataExport.prepare(f.scope)

    records =
      Enum.flat_map(1..snapshot.pages, fn page ->
        assert {:ok, %{page: ^page, version: 1, records: entries}} =
                 DataExport.page(f.scope, snapshot.id, page)

        assert length(entries) in 1..200
        entries
      end)

    events = for %{"category" => "security_event", "data" => event} <- records, do: event
    exported_ids = for %{"action" => "session.sign_in", "id" => id} <- events, do: id
    assert Enum.sort(exported_ids) == rows |> Enum.map(& &1.id) |> Enum.sort()

    assert Enum.any?(
             records,
             &match?(
               %{
                 "category" => "external_identity",
                 "data" => %{"subject" => "public-subject-fixture"}
               },
               &1
             )
           )

    content = Jason.encode!(records)

    for forbidden <- [
          f.other.email,
          "other_account",
          "other_actor",
          "newer_event",
          "client-field-excluded",
          "private audit details",
          "someone-elses-resource",
          "hashed_password",
          "token_hash",
          "totp_secret",
          "raw_assertion"
        ] do
      refute content =~ forbidden
    end
  end

  test "the export carries efficiency findings about the person's own work, nobody else's", f do
    project = Ixway.MyUsageFixtures.project()

    Repo.insert_all(
      AccessGrant,
      for user <- [f.user, f.other] do
        now = DateTime.utc_now(:second)

        %{
          user_id: user.id,
          project_id: project.id,
          role: "member",
          inserted_at: now,
          updated_at: now
        }
      end
    )

    seeds =
      for caller <- [Scope.for_user(f.user), Scope.for_user(f.other), nil],
          do: Ixway.EfficiencyFixtures.seed(project: project, caller: caller)

    owner = Access.scope(AccountsFixtures.user_fixture(%{role: "owner"}))

    {:ok, _} =
      Ixway.Efficiency.analyze(owner, project.id,
        since: hd(seeds).since,
        until: List.last(seeds).until
      )

    [mine, theirs, shared] =
      for seed <- seeds,
          do: Repo.get_by!(Ixway.Efficiency.Finding, virtual_key_id: seed.key.id)

    # Seeing everybody's findings does not put them in the owner's own export.
    for {scope, expected} <- [
          {f.scope, [mine]},
          {Scope.for_user(f.other), [theirs]},
          {owner, []}
        ] do
      {:ok, snapshot} = DataExport.prepare(scope)
      {:ok, page} = DataExport.page(scope, snapshot.id, 1)

      rows = fn kind -> for %{"category" => ^kind, "data" => data} <- page.records, do: data end
      findings = rows.("efficiency_finding")
      assert Enum.map(findings, & &1["id"]) == Enum.map(expected, & &1.id)

      assert Enum.map(rows.("efficiency_recommendation"), & &1["id"]) ==
               Enum.map(expected, & &1.issue_id)

      encoded = Jason.encode!(page.records)
      for other <- [mine, theirs, shared] -- expected, do: refute(encoded =~ other.id)
      refute encoded =~ "Required reference material"
      for row <- findings, do: refute(Map.has_key?(row, "group_key"))
    end
  end

  test "a shared project grant exports only this account's grant, irrespective of other project content",
       f do
    project_record = Ixway.MyUsageFixtures.project()
    project = project_record.id
    attrs = %{project_id: project, role: "member"}

    for user <- [f.user, f.other] do
      Repo.insert!(
        AccessGrant.changeset(
          %AccessGrant{},
          Map.put(attrs, :user_id, user.id)
        )
      )
    end

    shared =
      Ixway.EfficiencyFixtures.seed(
        project: project_record,
        text: "shared project private prompt",
        requests: 1
      )

    other =
      Ixway.EfficiencyFixtures.seed(
        project: project_record,
        caller: Scope.for_user(f.other),
        text: "other member private prompt",
        requests: 1
      )

    assert shared.key.owner_user_id == nil
    assert other.key.owner_user_id == f.other.id

    {:ok, snapshot} = DataExport.prepare(f.scope)
    {:ok, page} = DataExport.page(f.scope, snapshot.id, 1)
    encoded = Jason.encode!(page)

    for private <- [
          shared.key.id,
          other.key.id,
          "shared project private prompt",
          "other member private prompt"
        ] do
      refute encoded =~ private
    end

    grants = for %{"category" => "project_grant", "data" => grant} <- page.records, do: grant
    assert [%{"project_id" => ^project}] = grants

    assert Map.keys(page.inventory.included) |> Enum.sort() ==
             Enum.sort(
               ~w(account cloud_agent_connection cloud_agent_run company_signin_recovery efficiency_finding efficiency_recommendation external_identity project_grant unit_grant personal_key passkey mcp_credential security_event news_read news_dismissal news_reaction news_view)a
             )

    refute Map.has_key?(page.inventory.included, :request)
  end

  test "declared MCP servers on the person's own requests are not exported, and say why", f do
    project = Ixway.MyUsageFixtures.project()

    Repo.insert!(
      AccessGrant.changeset(%AccessGrant{}, %{
        project_id: project.id,
        role: "member",
        user_id: f.user.id
      })
    )

    own =
      Ixway.EfficiencyFixtures.seed(
        project: project,
        caller: f.scope,
        text: "own request with a declared server",
        requests: 1
      )

    assert own.key.owner_user_id == f.user.id
    [request_id] = own.ids
    request = Repo.get!(Ixway.Observe.RequestRecord, request_id)

    Repo.insert!(%Ixway.Observe.RequestMCPServer{
      gateway_request_id: request.id,
      project_id: request.project_id,
      ordinal: 0,
      provider: "anthropic",
      label: "export-boundary-server",
      origin: "https://export-boundary.example",
      transport: "url",
      auth_mode: "token",
      requested_at: request.requested_at
    })

    {:ok, snapshot} = DataExport.prepare(f.scope)

    records =
      Enum.flat_map(1..snapshot.pages, fn page ->
        {:ok, %{records: records}} = DataExport.page(f.scope, snapshot.id, page)
        records
      end)

    # The key is the person's own and is exported; the declaration reached
    # through it is not.
    assert Enum.any?(records, &match?(%{"category" => "personal_key"}, &1))
    refute Jason.encode!(records) =~ "export-boundary"

    inventory = DataExport.inventory()
    assert "request_mcp_servers" in inventory.store_treatment.follow_ledger_retention
    assert Enum.any?(inventory.excluded, &(&1 =~ "MCP servers declared"))
  end

  test "each page requires the same current, assured human session", f do
    assert {:ok, snapshot} = DataExport.prepare(f.scope)
    assert {:error, :not_found} = DataExport.page(Scope.for_user(f.other), snapshot.id, 1)
    assert {:error, :forbidden} = DataExport.prepare(Access.deployment_operator())

    assert {:error, :forbidden} =
             DataExport.page(%{f.scope | auth_session_id: nil}, snapshot.id, 1)

    assert {:error, :not_found} = DataExport.page(f.scope, snapshot.id, 0)
    assert {:error, :not_found} = DataExport.page(f.scope, snapshot.id, snapshot.pages + 1)
    Repo.delete!(Repo.get!(UserToken, f.scope.auth_session_id))
    assert {:error, :forbidden} = DataExport.page(f.scope, snapshot.id, 1)
    assert {:error, :forbidden} = DataExport.prepare(f.scope)
  end

  test "expiry blocks access before cleanup and a new snapshot cannot be pruned by an old cleanup",
       f do
    assert {:ok, first} = DataExport.prepare(f.scope)

    Repo.query!(
      "UPDATE account_export_pages SET expires_at=timezone('utc',now())-interval '1 minute' WHERE user_id=$1",
      [Ecto.UUID.dump!(f.user.id)]
    )

    assert {:error, :not_found} = DataExport.page(f.scope, first.id, 1)
    assert DataExport.prune_expired() == first.pages
    assert {:ok, second} = DataExport.prepare(f.scope)
    refute first.id == second.id
    assert DataExport.prune_expired() == 0
  end
end
