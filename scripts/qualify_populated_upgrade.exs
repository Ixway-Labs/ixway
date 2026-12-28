# MIX_ENV=test mise exec -- mix run --no-start scripts/qualify_populated_upgrade.exs
# Creates unique disposable databases using the test repository connection.
# The baseline applies every authorization-independent migration, including
# later-dated migrations; authorization-dependent follow-ups run forward.
# No existing database is migrated.
# Providers/jobs/real mail are disabled; no assembled artifact is qualified here.

defmodule Ixway.PopulatedUpgradeQualification do
  alias Ixway.{Access, Accounts, Release, Repo, SavedQueries}
  alias Ixway.Accounts.{MFA, Scope, User, UserToken}
  alias Ixway.Batches.{Batch, Cipher, Item}
  alias Ixway.Codex.Account
  alias Ixway.Gateway.{Key, KeyCache, Keys}
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Secret, Secrets, Settings}

  @authorization_first 20_260_929_000_100
  @authorization_last 20_260_929_000_800
  # API-key follow-ups depend on the original authorization schema. Name them
  # explicitly so unrelated migrations between or after them remain historical.
  @api_key_authorization_versions [
    20_260_930_202_014,
    20_260_930_202_022,
    20_260_930_203_218,
    20_260_930_211_735,
    20_260_930_213_146
  ]

  @served_identity_version 20_261_130_190_000
  @work_topics_version 20_261_202_120_000
  @rollup_input_version 20_261_211_120_000
  @previous_response_version 20_261_216_160_000
  @served_response_lookup_version 20_261_216_160_100
  @item_reference_version 20_261_217_183_000
  @served_item_lookup_version 20_261_217_183_100

  # These query-view extensions call the authorization migration's
  # ixq_session_project/1 function and must follow that migration in the
  # forward upgrade, rather than appearing in the pre-authorization baseline.
  @query_authorization_versions [
    20_261_007_190_000,
    20_261_007_210_000,
    20_261_007_211_000,
    20_261_007_220_000,
    20_261_110_140_000,
    20_261_111_220_000,
    # ADR-0295's served columns and the ixq_requests view that publishes them.
    @served_identity_version,
    # ADR-0299 moves inferred work contexts into topics; it reads the
    # work_context column 20261007210000 adds, so it runs forward after it.
    @work_topics_version,
    # Invalid observed workspaces are removed after work_context exists.
    20_261_203_120_000,
    # Input columns on the rollups; re-creates ixq_spend at the authorization
    # migration's shape (ixq_rollup_project/3), so it runs forward.
    @rollup_input_version,
    # The continuation columns, and the lookup index over the served
    # response id the served-identity migration adds, so both run forward.
    @previous_response_version,
    @served_response_lookup_version,
    # The stored-item reference columns and their lookup index, likewise.
    @item_reference_version,
    @served_item_lookup_version
  ]

  # Consolidation reads virtual_keys.custody_kind/owner_user_id introduced by
  # 20260929000300. The findings and scan tables need only historical projects,
  # users and keys; the harness-source column needs only sessions. Those three
  # stay in the baseline so the forward pass exercises populated consolidation.
  @efficiency_consolidation_version 20_261_013_020_000
  # Add ephemeral worker coordination after the historical ledger is populated.
  @derive_claims_version 20_261_118_143_000
  # Exercise the physical index change against populated legacy ledger rows.
  @findings_index_version 20_261_106_003_152
  # Backfill populated legacy occurrence rows (no kind/discriminator) forward.
  @occurrence_identity_version 20_261_113_130_000
  @audit_command_match_version 20_261_122_225_126
  # Schedules and the saved settings of a populated installation decide what
  # detection does after the upgrade.
  @organization_detection_version 20_261_225_090_000
  @recent_webhook_receipts_version 20_261_129_030_001
  @intelligence_checks_version 20_261_129_210_000
  # A new ledger dependent, created forward beside populated ledger rows.
  @request_mcp_servers_version 20_261_201_120_000
  @cloud_agent_pilot_version 20_261_204_150_000

  # The role-widening migration drops and recreates users_access_role, which
  # the authorization migration creates, so it follows that migration.
  @role_widening_versions [20_261_015_062_541]

  # External-management identity must be added to the populated legacy database,
  # not quietly preinstalled in the historical baseline of this drill.
  @integration_contract_versions [
    20_261_031_061_500,
    20_261_030_212_343,
    20_261_018_213_029,
    20_261_018_233_000,
    20_261_019_001_000,
    20_261_019_043_000,
    20_261_020_180_000,
    20_261_021_010_000,
    20_261_116_004_940,
    20_261_116_010_000,
    20_261_122_190_000,
    20_261_128_192_000,
    20_261_128_210_000,
    20_261_129_203_000
  ]

  # Run the sign-in schema changes after seeding the legacy accounts and tokens.
  # The OIDC attempt source depends on the integration-contract migration.
  @browser_idle_policy_version 20_261_201_130_000
  @control_mcp_oauth_version 20_261_204_190_000
  @sign_in_hardening_versions [
    20_261_118_150_000,
    20_261_118_150_100,
    20_261_128_203_500,
    @browser_idle_policy_version,
    @control_mcp_oauth_version
  ]

  def run do
    ensure!(Mix.env() == :test, "requires MIX_ENV=test")
    ensure!(Process.whereis(Ixway.Supervisor) == nil, "requires mix run --no-start")
    ensure!(System.get_env("QUERY_DATABASE_URL") in [nil, ""], "unset QUERY_DATABASE_URL")
    Application.ensure_all_started(:ecto_sql)
    Logger.configure(level: :warning)
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    base = Application.fetch_env!(:ixway, Repo)
    directory = Path.join(System.tmp_dir!(), "ixway-upgrade-migrations-" <> suffix)
    File.mkdir!(directory)
    Process.put(:upgrade_databases, [])
    # The same historical migration modules intentionally run against several
    # disposable databases. Keep their expected redefinition noise out of CI.
    conflicts = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      historical_migrations!(directory)
      good = database_config(base, "ixway_upgrade_good_" <> suffix)
      bad = database_config(base, "ixway_upgrade_bad_" <> suffix)
      restored = database_config(base, "ixway_upgrade_restore_" <> suffix)
      create!(good)
      create!(bad)
      fixture = baseline!(good, directory, false)
      corrupt = baseline!(bad, directory, true)
      # An isolated premigration snapshot is the recovery source. The separate
      # local OSS qualification covers pg_dump/restore and all eight ciphertext
      # columns; this drill specifically proves upgrade refusal/recovery.
      create!(Keyword.put(restored, :template, bad[:database]))
      qualify_refusal!(bad, corrupt)
      Application.put_env(:ixway, Repo, good)
      legacy_browser = seed_before_browser_policy!(fixture)
      :ok = Release.migrate()
      qualify_derive_claims_upgrade!()
      qualify_audit_command_match_upgrade!(fixture)
      qualify_findings_index_upgrade!(fixture)
      qualify_rollup_input_upgrade!(fixture)
      qualify_organization_detection_upgrade!(fixture)
      configure_runtime!()
      {:ok, _} = Application.ensure_all_started(:ixway)
      qualify_legacy_mcp!(legacy_browser)
      qualify_legacy_browser!(legacy_browser)
      qualify_data!(fixture)
      qualify_readmission!(fixture)
      qualify_legacy_cipher!(fixture)
      :ok = Application.stop(:ixway)
      qualify_recovery!(restored, corrupt)
      IO.puts("POPULATED OSS UPGRADE QUALIFICATION PASSED")
    after
      Application.stop(:ixway)
      cleanup!()
      File.rm_rf!(directory)
      Application.put_env(:ixway, Repo, base)
      Code.put_compiler_option(:ignore_module_conflict, conflicts)
    end
  end

  defp seed_before_browser_policy!(fixture) do
    {:ok, legacy, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        Ecto.Migrator.run(repo, :up, to_exclusive: @browser_idle_policy_version)

        # Accounts from before authorization start pending. A person whose
        # scans were still running had been activated since.
        repo.query!("UPDATE users SET status = 'active', role = 'operator', people_read = true WHERE id = $1::text::uuid", [
          fixture.custodian
        ])

        now = DateTime.utc_now(:second)

        user =
          Repo.insert!(%User{
            email: "legacy-browser@example.test",
            role: "member",
            status: "active",
            confirmed_at: now
          })

        token = :crypto.strong_rand_bytes(32)
        authenticated_at = DateTime.add(now, -90, :minute)

        Repo.query!(
          """
          INSERT INTO users_tokens(id, user_id, token, context, authenticated_method,
                                   authenticated_at, inserted_at, active_at)
          VALUES ($1::text::uuid, $2::text::uuid, $3, 'session', 'magic_link', $4, $4, $5)
          """,
          [
            Ecto.UUID.generate(),
            user.id,
            token,
            DateTime.to_naive(authenticated_at),
            DateTime.to_naive(DateTime.add(now, -1, :day))
          ],
          log: false
        )

        mcp = "ixm_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        Repo.query!(
          """
          INSERT INTO mcp_tokens(id, user_id, name, token_hash, scopes, all_projects,
                                 expires_at, inserted_at, updated_at)
          VALUES ($1::text::uuid, $2::text::uuid, 'Legacy MCP grant', $3,
                  ARRAY['self:read'], true, $5, $4, $4)
          """,
          [
            Ecto.UUID.generate(),
            user.id,
            :crypto.hash(:sha256, mcp),
            now,
            DateTime.add(now, 1, :day)
          ],
          log: false
        )

        %{
          token: token,
          mcp: mcp,
          user_id: user.id,
          hard_deadline: DateTime.add(authenticated_at, 2, :hour)
        }
      end)

    legacy
  end

  defp qualify_legacy_mcp!(legacy) do
    ensure!(
      Settings.current_resolution("security.control_mcp_oauth_enabled") ==
        %{key: "security.control_mcp_oauth_enabled", value: false, source: :default},
      "Control MCP OAuth defaults off after the populated upgrade"
    )

    {:ok, grant} = Tokens.authenticate(legacy.mcp)
    ensure!(grant.user_id == legacy.user_id, "legacy personal MCP grant keeps its holder")

    ensure!(
      grant.scopes == MapSet.new([:self_read]),
      "legacy personal MCP grant keeps its scopes"
    )

    Repo.delete!(Repo.get!(Ixway.MCP.Token, grant.token_id))

    IO.puts(
      "PASS populated upgrade defaults Control MCP OAuth off and keeps personal token access"
    )
  end

  defp qualify_legacy_browser!(legacy) do
    ensure!(
      match?(
        {:ok, %User{id: id}, %{idle_deadline: nil, hard_deadline: deadline}}
        when id == legacy.user_id and deadline == legacy.hard_deadline,
        Accounts.browser_session(legacy.token)
      ),
      "a usable pre-upgrade browser token keeps its original expiry and ignores historical activity"
    )

    Repo.delete!(Repo.get!(User, legacy.user_id))
  end

  defp historical_migrations!(directory) do
    for path <- Path.wildcard("priv/repo/migrations/*.exs") do
      version =
        path |> Path.basename() |> String.split("_", parts: 2) |> hd() |> String.to_integer()

      unless authorization_migration?(version),
        do: File.cp!(path, Path.join(directory, Path.basename(path)))
    end
  end

  defp authorization_migration?(version),
    do:
      version in @authorization_first..@authorization_last or
        version in @api_key_authorization_versions or
        version in @query_authorization_versions or
        version in @role_widening_versions or
        version in [
          20_261_029_012_500,
          20_261_029_012_600,
          20_261_029_022_000,
          20_261_029_030_000
        ] or
        version in @integration_contract_versions or
        version == @derive_claims_version or
        version in @sign_in_hardening_versions or
        version in [
          20_261_125_170_000,
          20_261_126_021_948,
          20_261_128_204_800,
          20_261_128_211_000,
          @audit_command_match_version,
          @recent_webhook_receipts_version,
          @intelligence_checks_version,
          @request_mcp_servers_version,
          @cloud_agent_pilot_version,
          @efficiency_consolidation_version,
          @findings_index_version,
          @occurrence_identity_version,
          @organization_detection_version
        ]

  defp baseline!(config, directory, invalid?) do
    Application.put_env(:ixway, Repo, config)

    {:ok, fixture, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        Ecto.Migrator.run(repo, directory, :up, all: true, log: false)

        ensure!(
          @efficiency_consolidation_version not in Ecto.Migrator.migrated_versions(repo) and
            Repo.query!("SELECT to_regclass('public.efficiency_issues') IS NULL").rows == [[true]],
          "custody-dependent consolidation is absent from the historical baseline"
        )

        ensure!(
          Repo.query!(
            "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='virtual_keys' AND column_name IN ('custody_kind','owner_user_id')"
          ).rows == [[0]],
          "historical credentials have no authorization custody columns"
        )

        fixture = seed!(invalid?)

        Map.merge(fixture, %{
          versions: Ecto.Migrator.migrated_versions(repo),
          columns: columns(),
          ledger: ledger(),
          money: money()
        })
      end)

    fixture
  end

  defp seed!(invalid?) do
    ids =
      Map.new(
        [
          :owner,
          :member,
          :alpha,
          :beta,
          :gamma,
          :custodian,
          :key,
          :mixed,
          :pruned,
          :saved,
          :webhook_receipt,
          :efficiency_finding,
          :occurrence_request,
          :principal,
          :unit,
          :batch,
          :item,
          :account
        ],
        &{&1, Ecto.UUID.generate()}
      )

    password = "local-upgrade-password-only"
    password_hash = Bcrypt.hash_pwd_salt(password)
    token = :crypto.strong_rand_bytes(32)
    key_token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    for {id, email} <- [
          {ids.owner, "upgrade-owner@example.test"},
          {ids.member, "upgrade-member@example.test"}
        ] do
      Repo.query!(
        "INSERT INTO users(id,email,hashed_password,confirmed_at,inserted_at,updated_at) VALUES ($1::text::uuid,$2,$3,now(),now(),now())",
        [id, email, password_hash]
      )
    end

    Repo.query!(
      "INSERT INTO users_tokens(id,user_id,token,context,authenticated_at,inserted_at) VALUES ($1::text::uuid,$2::text::uuid,$3,'session',now(),now())",
      [Ecto.UUID.generate(), ids.member, token]
    )

    owner_proofs = seed_owner_proofs!(ids.owner)

    for {id, slug} <- [
          {ids.alpha, "upgrade-alpha"},
          {ids.beta, "upgrade-beta"},
          {ids.gamma, "upgrade-gamma"}
        ] do
      Repo.query!(
        "INSERT INTO projects(id,slug,name,inserted_at,updated_at) VALUES ($1::text::uuid,$2,$2,now(),now())",
        [id, slug]
      )
    end

    Repo.query!(
      "INSERT INTO virtual_keys(id,name,key_hash,project_id,inserted_at,updated_at) VALUES ($1::text::uuid,'upgrade-legacy',$2,$3::text::uuid,now(),now())",
      [ids.key, :crypto.hash(:sha256, key_token), ids.alpha]
    )

    endpoint_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO webhook_endpoints(id,name,url,inserted_at,updated_at)
      VALUES ($1::text::uuid,'upgrade-receiver','https://receiver.invalid',now(),now())
      """,
      [endpoint_id]
    )

    Repo.query!(
      """
      INSERT INTO webhook_deliveries(id,webhook_endpoint_id,virtual_key_id,kind,"window",threshold,
                                     payload,attempts,last_error,inserted_at,updated_at)
      VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,'budget','monthly',80,'{}',1,'HTTP 503',now(),now())
      """,
      [ids.webhook_receipt, endpoint_id, ids.key]
    )

    Repo.query!(
      "INSERT INTO telemetry_credentials(id,project_id,name,token_hash,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'upgrade-telemetry',$3,now(),now())",
      [Ecto.UUID.generate(), ids.alpha, :crypto.hash(:sha256, "upgrade-telemetry")]
    )

    for {id, count} <- [{ids.mixed, 2}, {ids.pruned, 8}] do
      Repo.query!(
        "INSERT INTO sessions(id,virtual_key_id,source,started_at,last_seen_at,request_count,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'generated','2026-09-28 12:00:00','2026-09-28 12:01:00',$3,now(),now())",
        [id, ids.key, count]
      )
    end

    for {project, session, seq, cost, unpriced} <- [
          {ids.alpha, ids.mixed, 1, Decimal.new("0.125"), false},
          {ids.beta, ids.mixed, 2, Decimal.new("0.250"), false},
          {ids.alpha, ids.pruned, 3, nil, true}
        ] do
      Repo.query!(
        """
        INSERT INTO gateway_requests(id,virtual_key_id,project_id,derived_session_id,status,requested_at,inserted_at,cost_usd,unpriced,account_uuid,chain_id,chain_seq,row_hash,idempotency_key)
        VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,'ok','2026-09-28 12:00:00',now(),$5,$6,'upgrade-account','upgrade-corpus',$7,$8,$8)
        """,
        [
          Ecto.UUID.generate(),
          ids.key,
          project,
          session,
          cost,
          unpriced,
          seq,
          :crypto.hash(:sha256, "upgrade-#{seq}")
        ]
      )
    end

    for {dimension, value, count, cost} <- [
          {"key", ids.key, 3, "0.375"},
          {"identity", ids.key <> "|upgrade-account||", 3, "0.375"},
          {"model", "upgrade-model", 3, "0.375"}
        ] do
      Repo.query!(
        "INSERT INTO spend_rollups(bucket_start,dimension,dimension_value,requests,cost_usd,unpriced) VALUES ('2026-09-28 12:00:00',$1,$2,$3,$4,1)",
        [dimension, value, count, Decimal.new(cost)]
      )
    end

    Repo.query!(
      "INSERT INTO saved_queries(id,name,spec,owner_id,shared,pinned,inserted_at,updated_at) VALUES ($1::text::uuid,'Upgrade saved','{\"from\":\"requests\"}'::jsonb,$2::text::uuid,true,true,now(),now())",
      [ids.saved, ids.member]
    )

    Repo.query!(
      "INSERT INTO principals(id,project_id,kind,display_name,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'human','Upgrade principal',now(),now())",
      [ids.principal, ids.alpha]
    )

    Repo.query!(
      "INSERT INTO org_units(id,project_id,name,path,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'Upgrade team','/upgrade',now(),now())",
      [ids.unit, if(invalid?, do: ids.beta, else: ids.alpha)]
    )

    Repo.query!(
      "INSERT INTO memberships(id,principal_id,org_unit_id,valid_from,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,now(),now(),now())",
      [Ecto.UUID.generate(), ids.principal, ids.unit]
    )

    Repo.query!(
      "INSERT INTO principal_identities(id,principal_id,kind,value,source,valid_from,inserted_at,updated_at) VALUES ($1::text::uuid,$2::text::uuid,'account_uuid','upgrade-account','manual',now(),now(),now())",
      [Ecto.UUID.generate(), ids.principal]
    )

    # A legacy credential has no proven custodian. Forward consolidation must
    # retain its dismissed child without manufacturing an authorized parent.
    Repo.query!(
      """
      INSERT INTO efficiency_findings
        (id,project_id,virtual_key_id,type_id,type_version,grouping_version,group_key,
         source,review_state,review_revision,first_seen_at,last_seen_at,inserted_at,updated_at)
      VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,'ixway.tool_result_replay',
        '0.1.0','upgrade-fixture.v1','upgrade-legacy','local','dismissed',1,now(),now(),now(),now())
      """,
      [ids.efficiency_finding, ids.alpha, ids.key]
    )

    # Legacy input-position rows: no kind or discriminator column exists yet.
    for {position, hash} <- [{0, <<1, 2, 3>>}, {7, <<255, 0, 16>>}] do
      Repo.query!(
        """
        INSERT INTO efficiency_occurrences
          (id,finding_id,request_id,position,block_hash,requested_at,stored_bytes,inserted_at,updated_at)
        VALUES (gen_random_uuid(),$1::text::uuid,$2::text::uuid,$3,$4,now(),128,now(),now())
        """,
        [ids.efficiency_finding, ids.occurrence_request, position, hash]
      )
    end

    Repo.query!(
      "INSERT INTO users(id,email,confirmed_at,inserted_at,updated_at) VALUES ($1::text::uuid,'upgrade-custodian@example.test',now(),now(),now())",
      [ids.custodian]
    )

    # One project still being scanned, one its administrator had paused, and an
    # idle one whose scans had stopped without anybody turning them off.
    for {project, enabled, scanned_at} <- [
          {ids.alpha, true, NaiveDateTime.utc_now()},
          {ids.beta, false, NaiveDateTime.utc_now()},
          {ids.gamma, true, ~N[2026-09-01 12:00:00]}
        ] do
      Repo.query!(
        """
        INSERT INTO efficiency_schedules
          (id,project_id,custodian_id,enabled,revision,last_incremental_end,inserted_at,updated_at)
        VALUES (gen_random_uuid(),$1::text::uuid,$2::text::uuid,$3,1,$4,now(),now())
        """,
        [project, ids.custodian, enabled, scanned_at]
      )
    end

    legacy = seed_legacy_cipher!(ids)

    Repo.query!(
      """
      INSERT INTO oban_jobs(worker,queue,args,state,max_attempts)
      VALUES ('Ixway.Observe.Extract.Worker','extract',jsonb_build_object('turn_id',$1::text),'available',3)
      """,
      [Ecto.UUID.generate()]
    )

    Map.merge(ids, %{
      session_token: token,
      key_token: key_token,
      password_hash: password_hash,
      legacy: legacy
    })
    |> Map.merge(owner_proofs)
  end

  defp seed_owner_proofs!(owner_id) do
    owner = %User{id: owner_id, email: "upgrade-owner@example.test"}
    session = :crypto.strong_rand_bytes(32)
    {login, login_row} = UserToken.build_email_token(owner, "login")
    {change, change_row} = UserToken.build_email_token(owner, "change:" <> owner.email)

    for {token, context, recipient} <- [
          {session, "session", nil},
          {login_row.token, "login", owner.email},
          {change_row.token, change_row.context, "obsolete-upgrade-owner@example.test"}
        ] do
      Repo.query!(
        "INSERT INTO users_tokens(id,user_id,token,context,sent_to,authenticated_at,inserted_at) VALUES ($1::text::uuid,$2::text::uuid,$3,$4,$5,now(),now())",
        [Ecto.UUID.generate(), owner_id, token, context, recipient]
      )
    end

    %{owner_session: session, owner_login: login, owner_change: change}
  end

  defp seed_legacy_cipher!(ids) do
    root = Application.fetch_env!(:ixway, IxwayWeb.Endpoint) |> Keyword.fetch!(:secret_key_base)
    value = "synthetic-upgrade-provider-credential"
    domain = "ixway/operator-secret/v1"
    sealed = legacy_seal(root, domain, [domain, 0, "upgrade.provider", 0, "provider"], value)

    Repo.query!(
      "INSERT INTO operator_secrets(name,purpose,ciphertext,nonce,tag,inserted_at,updated_at) VALUES ('upgrade.provider','provider',$1,$2,$3,now(),now())",
      [sealed.ciphertext, sealed.nonce, sealed.tag]
    )

    credential = %{"token" => "synthetic-upgrade-batch"}
    config = %{"base_url" => "http://127.0.0.1:9"}
    payload = %{"model" => "upgrade-model"}
    result = %{"output" => "retained upgrade result"}
    account = %{"access_token" => "synthetic-upgrade-managed-account"}

    Repo.insert!(%Batch{
      id: ids.batch,
      key_id: ids.key,
      idempotency_key: "upgrade",
      digest: "upgrade",
      credential: legacy_cipher(root, credential, ids.batch <> ":credential"),
      native_config: legacy_cipher(root, config, ids.batch <> ":native_config"),
      expires_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
    })

    Repo.insert!(%Item{
      id: ids.item,
      batch_id: ids.batch,
      custom_id: "upgrade",
      position: 0,
      requested_model: "upgrade-model",
      state: "completed",
      payload: legacy_cipher(root, payload, ids.item <> ":payload"),
      result: legacy_cipher(root, result, ids.item <> ":result")
    })

    # Insert only historical columns: the current schema includes custody fields
    # that this populated preauthorization database does not have yet.
    Repo.insert_all(Account, [
      %{
        id: ids.account,
        label: "upgrade-account",
        provider_account_id: "synthetic-upgrade-account",
        state: "disabled",
        token_expires_at: 0,
        policy: %{"mode" => "round_robin"},
        credentials: legacy_cipher(root, account, "ixway/codex/account/" <> ids.account),
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }
    ])

    %{
      secret: value,
      credential: credential,
      config: config,
      payload: payload,
      result: result,
      account: account
    }
  end

  defp legacy_seal(root, domain, aad, plaintext) do
    nonce = :crypto.strong_rand_bytes(12)
    key = :crypto.hash(:sha256, [root, domain])

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, aad, true)

    %{nonce: nonce, tag: tag, ciphertext: ciphertext}
  end

  defp legacy_cipher(root, value, context) do
    sealed = legacy_seal(root, "ixway/batches/v1", context, Jason.encode!(value))
    <<1, sealed.nonce::binary, sealed.tag::binary, sealed.ciphertext::binary>>
  end

  defp qualify_refusal!(config, fixture) do
    Application.put_env(:ixway, Repo, config)

    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        refused =
          try do
            Ecto.Migrator.run(repo, :up, all: true, log: false)
            false
          rescue
            error in Postgrex.Error ->
              error.postgres.code == :check_violation and
                String.contains?(error.postgres.message, "Authorization upgrade refused")
          end

        ensure!(refused, "invalid legacy organization relationship refuses upgrade")

        ensure!(
          Ecto.Migrator.migrated_versions(repo) == fixture.versions,
          "refusal preserves every migration version"
        )

        ensure!(columns() == fixture.columns, "refusal preserves preauthorization schema")

        ensure!(
          ledger() == fixture.ledger and money() == fixture.money,
          "refusal preserves financial history"
        )

        :ok
      end)

    IO.puts("PASS invalid relationship refusal before any authorization migration commits")
  end

  defp qualify_data!(fixture) do
    ensure!(
      Settings.value!("gateway.raw_capture") == false,
      "upgrading an existing gateway preserves its implicit capture opt-out"
    )

    ensure!(
      Repo.get!(User, fixture.member).home_space == "me",
      "existing account starts in Personal"
    )

    ensure!(
      @recent_webhook_receipts_version not in fixture.versions and
        Repo.query!(
          "SELECT to_regclass('public.webhook_deliveries_inserted_at_id_index') IS NOT NULL"
        ).rows ==
          [[true]] and
        Repo.get!(Ixway.Operability.WebhookDelivery, fixture.webhook_receipt).last_error ==
          "HTTP 503",
      "forward upgrade indexes existing webhook delivery receipts and preserves their results"
    )

    legacy_account = Repo.get!(Account, fixture.account)

    ensure!(
      is_nil(legacy_account.contributor_user_id) and is_nil(legacy_account.withdrawn_at),
      "legacy subscription remains deployment-managed after custody migration"
    )

    ensure!(
      legacy_account.reset_policy == %{} and legacy_account.reset_attempt == %{},
      "legacy subscription starts with banked reset redemption disabled"
    )

    qualify_efficiency_consolidation!(fixture)

    ensure!(
      !Repo.get!(User, fixture.owner).intelligence_invitation_dismissed,
      "existing owners retain optional Intelligence setup"
    )

    qualify_owner_proof_refusal!(fixture)

    runtime_column =
      Repo.query!("""
      SELECT data_type, is_nullable FROM information_schema.columns
       WHERE table_schema = 'public' AND table_name = 'intelligence_connection_checks'
         AND column_name = 'runtime_id'
      """).rows

    ensure!(
      Repo.aggregate(Ixway.Intelligence.ConnectionCheck, :count) == 0 and
        runtime_column == [["uuid", "NO"]],
      "upgraded installations require the originating runtime for each new Intelligence check"
    )

    declared_cascade =
      Repo.query!("""
      SELECT count(*) FROM pg_constraint
       WHERE conrelid = 'public.request_mcp_servers'::regclass AND contype = 'f'
         AND confrelid = 'public.gateway_requests'::regclass AND confdeltype = 'c'
      """).rows

    ensure!(
      @request_mcp_servers_version not in fixture.versions and
        Repo.aggregate("request_mcp_servers", :count) == 0 and declared_cascade == [[1]],
      "forward upgrade adds an empty declared-MCP-server table that cascades with the ledger"
    )

    ensure!(
      @cloud_agent_pilot_version not in fixture.versions and
        Repo.aggregate(Ixway.CloudAgents.Connection, :count) == 0 and
        Repo.aggregate(Ixway.CloudAgents.Run, :count) == 0,
      "forward upgrade adds the cloud agent pilot without creating a connection or run"
    )

    ensure!(ledger() == fixture.ledger, "ledger bytes and financial columns conserved")
    ensure!(money() == fixture.money, "rollup financial counters conserved")

    # ADR-0295: rows settled before the served columns keep their row_hash
    # (asserted just above) and read as not recorded, never as an answer.
    ensure!(
      @served_identity_version not in fixture.versions and
        Repo.query!(
          "SELECT count(*), count(served_model), count(served_source), count(served_config_fingerprint), count(served_service_tier), count(served_response_id), count(provider_conversation_id) FROM gateway_requests"
        ).rows == [[length(fixture.ledger), 0, 0, 0, 0, 0, 0]] and
        Repo.query!(
          "SELECT count(*) FROM ixq_requests WHERE served_model IS NOT NULL OR served_source IS NOT NULL OR provider_conversation_id IS NOT NULL"
        ).rows == [[0]],
      "pre-existing ledger rows keep their hashes and read NULL served fields"
    )

    IO.puts("PASS pre-existing ledger rows keep row_hash and read NULL provider-reported serving")

    # Rows settled before the continuation columns read as not
    # recorded, and the concurrent lookup index is built valid over them.
    ensure!(
      @previous_response_version not in fixture.versions and
        @served_response_lookup_version not in fixture.versions and
        Repo.query!(
          "SELECT count(*), count(previous_response_id), count(prefix_link) FROM gateway_requests"
        ).rows == [[length(fixture.ledger), 0, 0]] and
        Repo.query!(
          "SELECT i.indisvalid AND i.indisready FROM pg_index i WHERE i.indexrelid = to_regclass('gateway_requests_served_response_lookup')"
        ).rows == [[true]],
      "pre-existing ledger rows read NULL continuation links and the lookup index is valid"
    )

    IO.puts("PASS pre-existing ledger rows read NULL continuation links; lookup index valid")

    # Likewise the stored-item reference columns and their GIN index.
    ensure!(
      @item_reference_version not in fixture.versions and
        @served_item_lookup_version not in fixture.versions and
        Repo.query!(
          "SELECT count(*), count(served_item_ids), count(item_reference_id) FROM gateway_requests"
        ).rows == [[length(fixture.ledger), 0, 0]] and
        Repo.query!(
          "SELECT i.indisvalid AND i.indisready FROM pg_index i WHERE i.indexrelid = to_regclass('gateway_requests_served_item_lookup')"
        ).rows == [[true]],
      "pre-existing ledger rows read NULL item references and the item index is valid"
    )

    IO.puts("PASS pre-existing ledger rows read NULL item references; item index valid")

    ensure!(
      @work_topics_version not in fixture.versions and
        Repo.query!("""
        SELECT count(*) FROM information_schema.columns
         WHERE table_schema = 'public' AND column_name = 'topics'
           AND table_name IN ('turn_insights', 'session_insights')
        """).rows == [[2]],
      "forward upgrade adds label topics after the work-context column exists"
    )

    ensure!(
      Repo.get!(User, fixture.member).hashed_password == fixture.password_hash,
      "password hash retained"
    )

    ensure!(
      Repo.get!(User, fixture.member).status == "pending",
      "legacy users require explicit admission"
    )

    ensure!(
      is_nil(Accounts.get_user_by_session_token(fixture.session_token)),
      "legacy session cannot bypass pending admission"
    )

    ensure!(
      Repo.get!(Key, fixture.key).custody_kind == "legacy",
      "legacy credential custody remains explicit"
    )

    ensure!(
      Repo.get!(Key, fixture.key).key_hash == :crypto.hash(:sha256, fixture.key_token),
      "legacy bearer identity retained"
    )

    ensure!(
      Repo.query!("SELECT shared FROM saved_queries WHERE id=$1::text::uuid", [fixture.saved]).rows ==
        [[false]],
      "legacy shared definitions become private"
    )

    ensure!(
      Repo.query!(
        "SELECT user_id::text FROM saved_query_pins WHERE saved_query_id=$1::text::uuid",
        [fixture.saved]
      ).rows == [[fixture.member]],
      "owner pin preserved"
    )

    ensure!(
      Repo.query!("SELECT DISTINCT project_scope_state,project_id FROM sessions").rows == [
        ["ambiguous", nil]
      ],
      "mixed/pruned legacy sessions remain unproven"
    )

    ensure!(
      Repo.query!(
        "SELECT ixq_session_project($1::text::uuid),ixq_rollup_project($2::text::uuid,'2026-09-28 12:00:00',3)",
        [fixture.mixed, fixture.key]
      ).rows == [[nil, nil]],
      "mixed history cannot claim current key custody"
    )

    ensure!(identity_unknown?(fixture), "mixed identity rollup remains unknown")

    ensure!(
      Repo.query!("SELECT state FROM oban_jobs WHERE worker='Ixway.Observe.Extract.Worker'").rows ==
        [["cancelled"]],
      "legacy unbound extraction is cancelled before reenqueue"
    )

    ensure!(
      Repo.query!(
        "SELECT project_id::text FROM principal_identities WHERE principal_id=$1::text::uuid",
        [fixture.principal]
      ).rows == [[fixture.alpha]],
      "identity namespace retains original project"
    )

    :ok = KeyCache.await_idle()

    ensure!(
      match?({:ok, _}, Keys.authenticate(fixture.key_token)),
      "existing legacy bearer remains usable under explicit legacy custody"
    )

    IO.puts(
      "PASS populated users/sessions/keys/saved pins, ambiguous content/reporting and financial conservation"
    )
  end

  defp identity_unknown?(fixture),
    do:
      Repo.query!("SELECT dimension_value FROM spend_rollups WHERE dimension='identity'").rows ==
        [["v2:unknown|" <> fixture.key <> "|upgrade-account||"]]

  defp qualify_readmission!(fixture) do
    {:ok, owner} = Access.bootstrap_owner("upgrade-owner@example.test")
    ensure!(owner.id == fixture.owner, "bootstrap reuses existing owner identity")
    ensure!(!owner.welcome_pending, "an existing confirmed owner skips the first-login welcome")
    qualify_owner_proof_refusal!(fixture)
    primary = Accounts.get_user_by_email_and_password(owner.email, "local-upgrade-password-only")
    # The HTTP controller establishes these server-side fields after verifying
    # the password; Accounts.get_user_by_email_and_password/2 is only lookup.
    primary = %{
      primary
      | authenticated_method: "password",
        authenticated_at: DateTime.utc_now(:second)
    }

    primary_token = Accounts.generate_user_session_token(primary)
    {primary, _} = Accounts.get_user_by_session_token(primary_token)

    {:ok, enrollment} =
      MFA.begin_enrollment(Scope.for_user(primary), "local-upgrade-password-only")

    factor = Base.decode32!(enrollment.secret, padding: false)
    {:ok, proven} = MFA.confirm_enrollment(Scope.for_user(primary), MFA.code(factor))
    owner_token = Accounts.generate_user_session_token(proven)
    {owner, _} = Accounts.get_user_by_session_token(owner_token)

    {:ok, {invitation, invite_token}} =
      Access.invite(Scope.for_user(owner), %{
        email: "upgrade-member@example.test",
        project_id: fixture.alpha,
        role: "member"
      })

    {:ok, pending} =
      Accounts.register_user(%{email: invitation.email, invitation_token: invite_token})

    ensure!(pending.id == fixture.member, "readmission reuses pending legacy identity")

    ensure!(
      is_nil(Accounts.get_user_by_session_token(fixture.session_token)),
      "readmission removes obsolete sessions"
    )

    {magic, row} = UserToken.build_email_token(pending, "login")
    Repo.insert!(row)
    {:ok, {active, _}} = Accounts.login_user_by_magic_link(magic, :accept)

    ensure!(
      active.status == "active" and active.hashed_password == fixture.password_hash,
      "fresh verified email admits existing password account"
    )

    token = Accounts.generate_user_session_token(active)
    ensure!(is_binary(token), "readmitted account receives valid session")

    ensure!(
      @browser_idle_policy_version not in fixture.versions and
        match?(
          %UserToken{idle_timeout_minutes: 60, active_at: %DateTime{}},
          Repo.get_by(UserToken, token: token)
        ),
      "forward browser-session upgrade applies the inactivity policy to fresh sign-ins"
    )

    {current, _} = Accounts.get_user_by_session_token(token)
    scope = Scope.for_user(current)

    ensure!(
      Access.allowed?(scope, :self_read, fixture.alpha),
      "readmitted member receives only invited project"
    )

    ensure!(not Access.allowed?(scope, :self_read, fixture.beta), "other project remains denied")

    ensure!(
      match?(
        %{id: id, pinned: true} when id == fixture.saved,
        SavedQueries.get(scope, fixture.saved)
      ),
      "readmitted owner retains the private definition and viewer pin"
    )

    ensure!(
      is_nil(SavedQueries.get(Scope.for_user(owner), fixture.saved)),
      "organization owner cannot read another person's private definition"
    )

    IO.puts(
      "PASS existing-owner bootstrap and verified invitation readmission without identity/password reassignment"
    )
  end

  defp qualify_owner_proof_refusal!(fixture) do
    ensure!(
      is_nil(Accounts.get_user_by_session_token(fixture.owner_session)),
      "bootstrap cannot revive a preauthorization owner cookie"
    )

    ensure!(
      is_nil(Accounts.get_user_by_magic_link_token(fixture.owner_login)),
      "bootstrap cannot revive a preauthorization owner login link"
    )

    {:ok, change_query} =
      UserToken.verify_change_email_token_query(
        fixture.owner_change,
        "change:upgrade-owner@example.test"
      )

    ensure!(
      not Repo.exists?(change_query),
      "bootstrap cannot revive a preauthorization owner email-change proof"
    )
  end

  defp qualify_legacy_cipher!(fixture) do
    verify_cipher!(fixture)
    legacy_rows = Release.encryption_inventory() |> Enum.filter(&(&1.key_id == "legacy"))

    ensure!(
      Enum.sum(Enum.map(legacy_rows, & &1.count)) == 6,
      "all six preauthorization ciphertext columns inventoried"
    )

    {:ok, 4} = Release.rotate_encryption()
    {:ok, 0} = Release.rotate_encryption()
    verify_cipher!(fixture)
    ring = Application.fetch_env!(:ixway, :encryption_keyring)

    Application.put_env(
      :ixway,
      :encryption_keyring,
      Keyword.put(ring, :allow_legacy_reads, false)
    )

    verify_cipher!(fixture)

    IO.puts(
      "PASS six legacy ciphertext columns remain readable through resumable rotation and legacy-root retirement"
    )
  end

  defp verify_cipher!(fixture) do
    batch = Repo.get!(Batch, fixture.batch)
    item = Repo.get!(Item, fixture.item)

    reads = [
      {Secrets.decrypt(Repo.get!(Secret, "upgrade.provider")), fixture.legacy.secret},
      {Cipher.open(batch.credential, fixture.batch <> ":credential"), fixture.legacy.credential},
      {Cipher.open(batch.native_config, fixture.batch <> ":native_config"),
       fixture.legacy.config},
      {Cipher.open(item.payload, fixture.item <> ":payload"), fixture.legacy.payload},
      {Cipher.open(item.result, fixture.item <> ":result"), fixture.legacy.result},
      {Cipher.open(
         Repo.get!(Account, fixture.account).credentials,
         "ixway/codex/account/" <> fixture.account
       ), fixture.legacy.account}
    ]

    ensure!(
      Enum.all?(reads, fn {read, expected} -> read == {:ok, expected} end),
      "legacy/current ciphertext semantic parity"
    )
  end

  defp qualify_recovery!(config, fixture) do
    Application.put_env(:ixway, Repo, config)

    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        ensure!(
          Ecto.Migrator.migrated_versions(repo) == fixture.versions and
            columns() == fixture.columns,
          "premigration recovery schema/version parity"
        )

        ensure!(
          ledger() == fixture.ledger and money() == fixture.money,
          "premigration recovery financial parity"
        )

        Repo.query!("UPDATE org_units SET project_id=$1::text::uuid WHERE id=$2::text::uuid", [
          fixture.alpha,
          fixture.unit
        ])

        Ecto.Migrator.run(repo, :up, all: true, log: false)
        qualify_efficiency_consolidation!(fixture)
        qualify_findings_indexes!()

        ensure!(
          ledger() == fixture.ledger and money() == fixture.money,
          "forward repair and migration preserve recovered financial history"
        )

        :ok
      end)

    IO.puts(
      "PASS isolated premigration snapshot recovery and forward repair after refused upgrade"
    )
  end

  defp qualify_derive_claims_upgrade! do
    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        %{rows: [[request_id]]} = repo.query!("SELECT id FROM gateway_requests LIMIT 1")
        :claimed = Ixway.Observe.DeriveClaim.run(Ecto.UUID.load!(request_id), fn -> :claimed end)
        %{rows: [[0]]} = repo.query!("SELECT count(*) FROM derive_claims")
        :ok
      end)

    IO.puts("PASS forward migration coordinates work on a pre-existing ledger row")
  end

  # Populated rollup rows folded before the Input columns existed must read
  # NULL (unknown), never 0, and the query view must publish the columns.
  defp qualify_rollup_input_upgrade!(fixture) do
    ensure!(@rollup_input_version not in fixture.versions, "rollup Input absent from baseline")

    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        %{rows: [[rows, unknown]]} =
          repo.query!(
            "SELECT count(*), count(*) FILTER (WHERE total_input_tokens IS NULL AND uncached_input_tokens IS NULL AND cache_write_tokens IS NULL) FROM spend_rollups"
          )

        ensure!(rows > 0 and rows == unknown, "populated spend rollups read Input as unknown")

        %{columns: columns} =
          repo.query!(
            "SELECT total_input_tokens, uncached_input_tokens, cache_write_tokens FROM ixq_spend LIMIT 0"
          )

        ensure!(
          columns == ~w(total_input_tokens uncached_input_tokens cache_write_tokens),
          "ixq_spend publishes the Input columns"
        )

        :ok
      end)

    IO.puts("PASS populated rollups read Input as unknown until a rebuild")
  end

  # An upgrade analyzes no project that was not already being scanned, and no
  # longer loses a project's choice with the account that made it.
  defp qualify_organization_detection_upgrade!(fixture) do
    ensure!(
      @organization_detection_version not in fixture.versions,
      "organization detection absent from baseline"
    )

    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        ensure!(
          repo.query!("SELECT value FROM operator_settings WHERE key = 'efficiency.detection'").rows ==
            [[%{"value" => "selected"}]],
          "a populated installation keeps detection to the projects it had enabled"
        )

        ensure!(
          repo.query!(
            "SELECT project_id::text, enabled FROM efficiency_schedules ORDER BY enabled DESC NULLS LAST"
          ).rows == [[fixture.alpha, true], [fixture.beta, false], [fixture.gamma, nil]],
          "running and paused projects keep their choice and a stopped one does not restart"
        )

        {:error, :kept} =
          repo.transaction(fn ->
            repo.query!("DELETE FROM users WHERE id = $1::text::uuid", [fixture.custodian])

            ensure!(
              repo.query!("SELECT count(*), count(custodian_id) FROM efficiency_schedules").rows ==
                [[3, 0]],
              "deleting the person who enabled a project keeps its schedule"
            )

            repo.rollback(:kept)
          end)

        :ok
      end)

    IO.puts("PASS upgrade keeps each project's detection choice and starts no new analysis")
  end

  defp qualify_audit_command_match_upgrade!(fixture) do
    ensure!(
      @audit_command_match_version not in fixture.versions,
      "audit matcher absent from baseline"
    )

    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        {:ok, :ok} =
          repo.transaction(fn ->
            repo.query!("SET TRANSACTION READ ONLY")

            commands = ["git commit", "git commit " <> <<0>>]
            [clean, unreadable] = Enum.map(commands, &Jason.encode!(%{input: %{command: &1}}))

            %{rows: [[true, nil]]} =
              repo.query!(
                "SELECT public.ixway_audit_tool_command_matches($1, $3), public.ixway_audit_tool_command_matches($2, $3)",
                [clean, unreadable, "git commit"]
              )

            :ok
          end)

        :ok
      end)

    IO.puts("PASS forward audit migration matches commands in a read-only transaction")
  end

  defp qualify_findings_index_upgrade!(fixture) do
    {:ok, :ok, _started} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        module = Ixway.Repo.Migrations.EnableHotFindingsUpdates

        ensure!(
          @findings_index_version not in fixture.versions,
          "findings indexes are absent from baseline"
        )

        qualify_findings_indexes!()
        :ok = Ecto.Migrator.down(repo, @findings_index_version, module, log: false)
        ensure!(ledger() == fixture.ledger, "index rollback retains ledger bytes and money")

        ensure!(
          Repo.query!(
            "SELECT count(*) FROM pg_indexes WHERE tablename='gateway_requests' AND indexname IN ('gateway_requests_cache_miss_class_index','gateway_requests_waste_index')"
          ).rows == [[2]],
          "rollback restores both read indexes"
        )

        # A valid index with our name but a different shape must refuse the
        # migration while the original read indexes remain available.
        Repo.query!(
          "CREATE INDEX gateway_requests_findings_cache_brin ON gateway_requests(requested_at)"
        )

        try do
          Ecto.Migrator.up(repo, @findings_index_version, module, log: false)
          raise "Unexpectedly accepted a different findings index"
        rescue
          error in RuntimeError ->
            ensure!(
              String.contains?(Exception.message(error), "Refusing unexpected or unusable"),
              "unexpected index shape refuses"
            )
        end

        Repo.query!("DROP INDEX gateway_requests_findings_cache_brin")

        ensure!(
          @findings_index_version not in Ecto.Migrator.migrated_versions(repo),
          "refused index upgrade is unrecorded"
        )

        cancel_findings_index_build!()
        :ok = Ecto.Migrator.up(repo, @findings_index_version, module, log: false)
        qualify_findings_indexes!()

        ensure!(
          ledger() == fixture.ledger and money() == fixture.money,
          "retried index upgrade conserves ledger and rollups"
        )

        :ok
      end)

    IO.puts(
      "PASS populated findings index upgrade, rollback, drift refusal and cancelled concurrent-build retry"
    )
  end

  defp cancel_findings_index_build! do
    config = Repo.config()

    ensure!(
      String.starts_with?(config[:database], "ixway_upgrade_good_"),
      "concurrent-build cancellation requires owned drill database"
    )

    options =
      Keyword.take(config, [:hostname, :port, :username, :password, :database, :ssl, :socket_dir])

    {:ok, snapshot} = Postgrex.start_link(options)
    {:ok, builder} = Postgrex.start_link(options)

    try do
      Postgrex.query!(snapshot, "BEGIN ISOLATION LEVEL REPEATABLE READ", [])
      Postgrex.query!(snapshot, "SELECT count(*) FROM gateway_requests", [])
      [[pid]] = Postgrex.query!(builder, "SELECT pg_backend_pid()", []).rows

      task =
        Task.async(fn ->
          Postgrex.query(
            builder,
            "CREATE INDEX CONCURRENTLY gateway_requests_findings_cache_brin ON gateway_requests USING brin(requested_at,cache_miss_class) WITH(pages_per_range=1,autosummarize=on)",
            [],
            timeout: 15_000
          )
        end)

      wait_for_index_snapshot!(pid, 200)

      ensure!(
        Repo.query!("SELECT pg_cancel_backend($1)", [pid]).rows == [[true]],
        "owned index build cancellation acknowledged"
      )

      ensure!(
        match?(
          {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}},
          Task.await(task, 5_000)
        ),
        "concurrent index build actually cancelled"
      )

      Postgrex.query!(snapshot, "COMMIT", [])

      ensure!(
        Repo.query!(
          "SELECT indisvalid FROM pg_index WHERE indexrelid='gateway_requests_findings_cache_brin'::regclass"
        ).rows == [[false]],
        "cancelled build leaves the invalid retry fixture"
      )
    after
      GenServer.stop(builder)
      GenServer.stop(snapshot)
    end
  end

  defp wait_for_index_snapshot!(_pid, 0),
    do: raise("Owned concurrent index build never reached its snapshot wait")

  defp wait_for_index_snapshot!(pid, remaining) do
    case Repo.query!(
           "SELECT phase FROM pg_stat_progress_create_index WHERE pid=$1 AND datname=current_database()",
           [pid]
         ).rows do
      [["waiting for old snapshots"]] ->
        :ok

      _ ->
        Process.sleep(25)
        wait_for_index_snapshot!(pid, remaining - 1)
    end
  end

  defp qualify_findings_indexes! do
    ensure!(
      Repo.query!(
        "SELECT c.relname,am.amname,i.indisvalid,i.indisready FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid JOIN pg_am am ON am.oid=c.relam WHERE c.relname IN ('gateway_requests_findings_cache_brin','gateway_requests_findings_waste_brin') ORDER BY c.relname"
      ).rows == [
        ["gateway_requests_findings_cache_brin", "brin", true, true],
        ["gateway_requests_findings_waste_brin", "brin", true, true]
      ],
      "both replacement indexes are valid and ready"
    )

    ensure!(
      Repo.query!(
        "SELECT count(*) FROM pg_indexes WHERE tablename='gateway_requests' AND indexname IN ('gateway_requests_cache_miss_class_index','gateway_requests_waste_index')"
      ).rows == [[0]],
      "old mutable B-tree indexes retired"
    )

    ensure!(
      Repo.query!(
        "SELECT 'fillfactor=80'=ANY(reloptions) FROM pg_class WHERE oid='gateway_requests'::regclass"
      ).rows == [[true]],
      "heap reserves update space without a rewrite"
    )
  end

  defp qualify_efficiency_consolidation!(fixture) do
    ensure!(
      @efficiency_consolidation_version not in fixture.versions and
        @efficiency_consolidation_version in Ecto.Migrator.migrated_versions(Repo),
      "custody-dependent consolidation executes in the forward upgrade"
    )

    ensure!(
      Repo.query!("SELECT custody_kind FROM virtual_keys WHERE id=$1::text::uuid", [fixture.key]).rows ==
        [["legacy"]],
      "forward consolidation does not infer credential custody"
    )

    ensure!(
      Repo.query!(
        "SELECT review_state,review_revision,issue_id FROM efficiency_findings WHERE id=$1::text::uuid",
        [fixture.efficiency_finding]
      ).rows == [["dismissed", 1, nil]],
      "consolidation preserves dismissed evidence without granting legacy custody a parent"
    )

    ensure!(
      Repo.query!("SELECT count(*) FROM efficiency_issues").rows == [[0]],
      "consolidation creates its schema but no issue from unproven legacy custody"
    )

    IO.puts(
      "PASS forward Efficiency consolidation preserves legacy review and custody boundaries"
    )

    qualify_occurrence_identity!(fixture)
  end

  defp qualify_occurrence_identity!(fixture) do
    ensure!(
      @occurrence_identity_version not in fixture.versions and
        @occurrence_identity_version in Ecto.Migrator.migrated_versions(Repo),
      "request occurrence identity executes in the forward upgrade"
    )

    ensure!(
      Repo.query!(
        "SELECT kind,position,encode(block_hash,'hex'),discriminator,predecessor_request_id,cold_tokens,cost_usd,cost_unpriced FROM efficiency_occurrences WHERE finding_id=$1::text::uuid ORDER BY position",
        [fixture.efficiency_finding]
      ).rows == [
        ["input_position", 0, "010203", "0:010203", nil, nil, nil, false],
        ["input_position", 7, "ff0010", "7:ff0010", nil, nil, nil, false]
      ],
      "legacy occurrences backfill as input positions with a position/hash discriminator"
    )

    # The same legacy occurrence is the same identity: a re-import is a no-op.
    Repo.query!(
      """
      INSERT INTO efficiency_occurrences
        (id,finding_id,request_id,kind,discriminator,position,block_hash,requested_at,stored_bytes,inserted_at,updated_at)
      VALUES (gen_random_uuid(),$1::text::uuid,$2::text::uuid,'input_position','0:010203',0,'\\x010203',now(),128,now(),now())
      ON CONFLICT (finding_id,request_id,kind,discriminator) DO NOTHING
      """,
      [fixture.efficiency_finding, fixture.occurrence_request]
    )

    ensure!(
      Repo.query!(
        "SELECT count(*) FROM efficiency_occurrences WHERE finding_id=$1::text::uuid",
        [fixture.efficiency_finding]
      ).rows == [[2]],
      "re-importing a backfilled occurrence adds no row"
    )

    # Both kinds are constrained: request rows carry no position or hash.
    ensure!(
      match?(
        {:error, %Postgrex.Error{postgres: %{constraint: "efficiency_occurrence_shape"}}},
        try do
          Repo.query(
            "INSERT INTO efficiency_occurrences (id,finding_id,request_id,kind,discriminator,position,requested_at,inserted_at,updated_at) VALUES (gen_random_uuid(),$1::text::uuid,$2::text::uuid,'request','x',1,now(),now(),now())",
            [fixture.efficiency_finding, fixture.occurrence_request]
          )
        rescue
          error -> {:error, error}
        end
      ),
      "request-kind rows with a position are refused"
    )

    IO.puts("PASS forward request occurrence identity backfills legacy positions idempotently")
  end

  defp columns,
    do:
      Repo.query!(
        "SELECT table_name,column_name,data_type,is_nullable FROM information_schema.columns WHERE table_schema='public' ORDER BY table_name,ordinal_position"
      ).rows

  defp ledger,
    do:
      Repo.query!(
        "SELECT id,cost_usd,saving_usd,baseline_cost_usd,unpriced,row_hash,prev_row_hash,chain_id,chain_seq,idempotency_key FROM gateway_requests ORDER BY id"
      ).rows

  defp money,
    do:
      Repo.query!(
        "SELECT dimension,sum(requests),sum(cost_usd),sum(saving_usd),sum(baseline_cost_usd),sum(unpriced),sum(token_rows),sum(input_tokens),sum(output_tokens) FROM spend_rollups GROUP BY dimension ORDER BY dimension"
      ).rows

  defp configure_runtime! do
    Application.put_env(:ixway, :encryption_keyring,
      current: "upgrade-v1",
      keys: %{"upgrade-v1" => :crypto.strong_rand_bytes(32)},
      allow_legacy_reads: true
    )

    Application.put_env(:ixway, :warm_caches, true)

    Application.put_env(
      :ixway,
      IxwayWeb.Endpoint,
      Keyword.put(Application.fetch_env!(:ixway, IxwayWeb.Endpoint), :server, false)
    )
  end

  defp database_config(base, name),
    do:
      base
      |> Keyword.delete(:url)
      |> Keyword.put(:database, name)
      |> Keyword.put(:pool, DBConnection.ConnectionPool)
      |> Keyword.put(:pool_size, 10)

  defp create!(config) do
    ensure!(
      Ecto.Adapters.Postgres.storage_up(config) == :ok,
      "create unique disposable upgrade database"
    )

    Process.put(:upgrade_databases, [config | Process.get(:upgrade_databases)])
  end

  defp cleanup! do
    for config <- Process.get(:upgrade_databases, []) do
      case Ecto.Adapters.Postgres.storage_down(config) do
        :ok -> :ok
        error -> raise "Disposable upgrade database cleanup failed: #{inspect(error)}"
      end
    end
  end

  defp ensure!(condition, label),
    do: if(condition, do: :ok, else: raise("Populated upgrade qualification failed: " <> label))
end

Ixway.PopulatedUpgradeQualification.run()
