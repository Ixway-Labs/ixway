defmodule Ixway.Accounts.DataExport do
  @moduledoc """
  A point-in-time, self-only account export. A single SQL statement selects
  every row and freezes bounded pages in the database. An interrupted reader
  can resume any page for one day, even if the source row has since changed.
  One snapshot per user bounds repeated preparation. The same authenticated
  subject must still satisfy the installation's protected-action policy on
  every read.
  """

  alias Ixway.{Access, Commands, Repo}
  alias Ixway.Accounts.Scope

  @sources [
    {:account, "users", "id = $1",
     ~w(id email confirmed_at role status identity_source home_space sidebar_mode intelligence_invitation_dismissed usage_analytics_opt_out self_content people_read content_read export_aggregate export_content inserted_at updated_at)},
    {:external_identity, "external_identities", "user_id = $1",
     ~w(id issuer subject status inserted_at updated_at)},
    {:company_signin_recovery,
     "(SELECT recovery_owner_id AS id, revision FROM oidc_identity_policy) AS recovery",
     "id = $1", ~w(id revision)},
    {:project_grant, "account_access_grants", "user_id = $1",
     ~w(id project_id role people_read content_read export_aggregate export_content expires_at inserted_at updated_at)},
    {:unit_grant, "account_unit_grants", "user_id = $1",
     ~w(id org_unit_id expires_at inserted_at updated_at)},
    {:personal_key, "virtual_keys", "owner_user_id = $1 AND custody_kind = 'personal'",
     ~w(id project_id inserted_at)},
    # Results of Ixway's own detection (ADR-0305), by custody: findings on the
    # person's personal keys and recommendations held for them.
    {:efficiency_finding,
     "(SELECT f.* FROM efficiency_findings f JOIN virtual_keys k ON k.id = f.virtual_key_id AND k.project_id = f.project_id WHERE k.custody_kind = 'personal' AND k.owner_user_id = $1) AS owned_findings",
     "true",
     ~w(id project_id issue_id type_id type_version review_state verification_state first_seen_at last_seen_at inserted_at)},
    {:efficiency_recommendation, "efficiency_issues",
     "scope_kind = 'individual' AND scope_subject_id = $1",
     ~w(id project_id type_id review_state inserted_at updated_at)},
    {:passkey, "account_passkeys", "user_id = $1", ~w(id name inserted_at last_used_at)},
    {:mcp_credential, "mcp_tokens", "user_id = $1",
     ~w(id scopes status expires_at last_used_at revoked_at inserted_at oauth_client_id oauth_resource)},
    {:cloud_agent_connection, "cloud_agent_connections", "owner_id = $1",
     ~w(id project_id repository starting_ref model inserted_at updated_at)},
    {:cloud_agent_run,
     "(SELECT r.* FROM cloud_agent_runs r JOIN cloud_agent_connections c ON c.id = r.connection_id WHERE c.owner_id = $1) AS owned_runs",
     "true",
     ~w(id state remote_status run_id usage reason cancel_requested_at inserted_at updated_at)},
    {:security_event, "account_access_audits", "actor_type = 'human' AND actor_id = $1",
     ~w(id action outcome occurred_at inserted_at)},
    # Product news (Tayori) keys the signed-in reader as the text `user:<id>`
    # (`IxwayWeb.NewsResolver`). A read row has no ID of its own: one per reader.
    {:news_read, "(SELECT $1::uuid AS id, reader, seen_at FROM tayori_reads) AS news_reads",
     "reader = 'user:' || $1::text", ~w(id seen_at)},
    {:news_dismissal,
     "(SELECT entry_id AS id, entry_id, reader, inserted_at FROM tayori_dismissals) AS news_dismissals",
     "reader = 'user:' || $1::text", ~w(id entry_id inserted_at)},
    {:news_reaction,
     "(SELECT entry_id AS id, entry_id, reader, emoji, inserted_at FROM tayori_reactions) AS news_reactions",
     "reader = 'user:' || $1::text", ~w(id entry_id emoji inserted_at)},
    {:news_view,
     "(SELECT entry_id AS id, entry_id, reader, source, day, count FROM tayori_views) AS news_views",
     "reader = 'user:' || $1::text", ~w(id entry_id source day count)}
  ]

  # Only compile-time field lists are selected. A new column never appears in
  # a download by default, including future authentication material.
  @records Enum.map_join(@sources, "\nUNION ALL\n", fn {kind, table, where, fields} ->
             """
             SELECT '#{kind}' AS category, item.id, to_jsonb(item) AS data
             FROM (SELECT #{Enum.join(fields, ", ")} FROM #{table} WHERE #{where}) AS item
             """
           end)

  @page_size 200
  @snapshot_sql """
  INSERT INTO account_export_pages(user_id, snapshot_id, page, page_count, as_of, expires_at, records)
  SELECT $1, $2, page, count(*) OVER (), statement_timestamp() AT TIME ZONE 'UTC',
         (statement_timestamp() AT TIME ZONE 'UTC') + interval '24 hours', records
  FROM (
    SELECT page, array_agg(jsonb_build_object('category', category, 'data', data)
                           ORDER BY category, id) AS records
    FROM (
      SELECT category, id, data,
             (row_number() OVER (ORDER BY category, id) - 1) / #{@page_size} + 1 AS page
      FROM (#{@records}) AS source
    ) AS numbered
    GROUP BY page
  ) AS pages
  """

  # Includes records which only refer to a user as operator, approver or
  # custodian. That relationship does not give the person the record.
  @store_treatment %{
    source_retention:
      ~w(account_access_audits account_access_grants account_unit_grants external_identities mcp_tokens oidc_identity_policy users virtual_keys),
    expire_after_one_day: ~w(account_export_pages),
    authentication_lifecycle: ~w(account_passkeys users_tokens),
    preserve_organization_history:
      ~w(account_invitations automation_identities configuration_changes efficiency_schedules local_inference_deployments local_inference_grants local_inference_resources local_inference_runs managed_authority_principals managed_owner_grants mcp_plans operator_operations operator_secret_changes operator_setting_changes),
    retain_tenant_inference_custody:
      ~w(tenant_dispatch_claims ixway_scope.inference_accounts ixway_scope.inference_routes ixway_scope.inference_reservations ixway_scope.inference_fences ixway_scope.inference_tenant_fences),
    protect_credential_custody:
      ~w(codex_accounts mcp_credential_entries operator_secrets operator_settings telemetry_credentials),
    # Text actor references (`user:<id>`), not foreign keys. Immutability
    # triggers reject every update and delete, so financial history keeps them.
    preserve_financial_history: ~w(billing_documents billing_events),
    # The news tables key a reader as `user:<id>`, not a foreign key: a
    # trigger on deleting the account erases them.
    erase_with_account:
      ~w(cloud_agent_connections cloud_agent_runs tayori_dismissals tayori_reactions tayori_reads tayori_views),
    # A targeted news post lists `user:<id>` among its audiences. Deleting the
    # account removes that audience and keeps the post; one addressed only to
    # that person is left with an audience no reader matches, never everyone.
    remove_reference_with_account: ~w(tayori_entries),
    review_for_third_party_information:
      ~w(ask_questions dashboards principals saved_queries saved_query_pins saved_views),
    # Findings reach a person through their key, recommendations through
    # `scope_subject_id`, neither a foreign key to accounts. Both are in the
    # export; the measurements, scans and review notes around them are not.
    # All expire thirty days after the last observed request, and turning
    # efficiency detection off deletes them.
    expire_with_efficiency_evidence:
      ~w(efficiency_assessments efficiency_comparisons efficiency_findings efficiency_issue_reviews efficiency_issues efficiency_occurrences efficiency_reviews efficiency_runs efficiency_scans),
    # No user key. Linkable to a person only through request -> key, as the
    # ledger is: organization configuration (an MCP server's origin, transport
    # and auth mode, ADR-0296), excluded from the export and deleted with its
    # ledger row by billing-history retention.
    follow_ledger_retention: ~w(request_mcp_servers)
  }

  @doc "Disclosure and retention inventory accompanying every version-one page."
  @spec inventory() :: map()
  def inventory do
    %{
      store_treatment: @store_treatment,
      included: Map.new(@sources, fn {kind, _, _, fields} -> {kind, fields} end),
      excluded: [
        "Passwords, tokens, token hashes, OAuth refresh counters, factor secrets, provider assertions and private keys",
        "Browser session activity timestamps, idle limits and policy revisions used to enforce session expiry",
        "Measurements behind your efficiency findings, and review notes, which another person may have written",
        "Other people's records, shared request or response content and organization-wide activity",
        "MCP servers declared in requests: organization configuration attributed to a key, not a person",
        "Bill of materials declarations: organization configuration naming no person; who changed them is in operator_setting_changes"
      ],
      retained: [
        "Downloading leaves source records unchanged. Audit and financial history follow installation retention settings.",
        "Efficiency findings and recommendations about your work are included. They are deleted thirty days after the last request behind them, or when efficiency detection is turned off. A download prepared before then keeps its copy for its one-day life.",
        "Shared inference assignments, dispatch IDs, key reservations and receipts belong to the tenant. Issuing a key grants no personal export or erasure authority over that history.",
        "Billing proposals, approvals and lifecycle events keep the user ID of the person who proposed or approved them. Database triggers reject updates and deletes of these records and no retention setting removes them, so the ID stays with the installation's financial history after offboarding.",
        "Product news you read, dismissed, reacted to or viewed is included and is deleted with your account. A news post addressed to you is kept for the installation without your ID in its audience. A post you published keeps your user ID as its publisher."
      ],
      unresolved: [
        "Gateway attribution, shared blocks, free text and aggregate telemetry cannot establish who a person is.",
        "Saved views, notifications, application data, backups and data held by other services require separate review."
      ]
    }
  end

  @doc "Prepare or resume the active snapshot for the signed-in person."
  @spec prepare(scope :: Scope.t() | nil) ::
          {:ok,
           %{
             id: Ecto.UUID.t(),
             pages: pos_integer(),
             as_of: DateTime.t(),
             expires_at: DateTime.t()
           }}
          | {:error, atom() | Ecto.Changeset.t()}
  def prepare(%Scope{actor_type: :human, actor_id: id} = scope) when is_binary(id) do
    with true <- Commands.writable?(),
         {:ok, binary} <- Ecto.UUID.dump(id) do
      Repo.transact(fn -> prepare_locked(scope, binary) end)
    else
      false -> {:error, :read_only}
      _ -> {:error, :forbidden}
    end
  end

  def prepare(_), do: {:error, :forbidden}

  defp prepare_locked(scope, user) do
    # Serializes preparation only for this account, including parallel nodes.
    Repo.query!("SELECT id FROM users WHERE id=$1 FOR NO KEY UPDATE", [user])

    with :ok <- authorize(scope) do
      case active(user) do
        {:ok, info} -> {:ok, info}
        :missing -> create(user, scope)
      end
    end
  end

  defp create(user, scope) do
    Repo.query!("DELETE FROM account_export_pages WHERE user_id=$1", [user])
    Repo.query!(@snapshot_sql, [user, Ecto.UUID.bingenerate()])
    with {:ok, _} <- Access.audit(scope, "account.export", nil, :allowed), do: active(user)
  end

  defp active(user) do
    case Repo.query!(
           "SELECT snapshot_id, page_count, as_of, expires_at FROM account_export_pages WHERE user_id=$1 AND page=1 AND expires_at > (clock_timestamp() AT TIME ZONE 'UTC')",
           [user]
         ).rows do
      [[id, count, at, expiry]] ->
        {:ok, %{id: Ecto.UUID.load!(id), pages: count, as_of: utc(at), expires_at: utc(expiry)}}

      [] ->
        :missing
    end
  end

  @doc "Read a single immutable page under freshly checked account/session authority."
  @spec page(scope :: Scope.t() | nil, snapshot :: Ecto.UUID.t(), page :: pos_integer()) ::
          {:ok, map()} | {:error, :forbidden | :not_found}
  def page(%Scope{actor_type: :human, actor_id: user} = scope, snapshot, page)
      when is_integer(page) and page in 1..2_147_483_647 do
    with :ok <- authorize(scope),
         {:ok, owner_id} <- Ecto.UUID.dump(user),
         {:ok, snapshot_id} <- Ecto.UUID.dump(snapshot),
         [[as_of, expires, count, records]] <-
           Repo.query!(
             """
             SELECT as_of, expires_at, page_count, records FROM account_export_pages
             WHERE user_id=$1 AND snapshot_id=$2 AND page=$3 AND expires_at > (clock_timestamp() AT TIME ZONE 'UTC')
             """,
             [owner_id, snapshot_id, page]
           ).rows do
      {:ok,
       %{
         version: 1,
         subject_id: user,
         snapshot_id: snapshot,
         as_of: utc(as_of),
         expires_at: utc(expires),
         page: page,
         pages: count,
         inventory: inventory(),
         records: records
       }}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def page(_, _, _), do: {:error, :not_found}

  defp authorize(%Scope{auth_session_id: session_id} = scope) when is_binary(session_id) do
    if Access.assured?(Access.refresh(scope)), do: :ok, else: {:error, :forbidden}
  end

  defp authorize(_), do: {:error, :forbidden}

  defp utc(naive), do: DateTime.from_naive!(naive, "Etc/UTC")

  @doc false
  @spec prune_expired() :: non_neg_integer()
  def prune_expired do
    Repo.query!("""
    DELETE FROM account_export_pages WHERE (user_id, page) IN (
      SELECT user_id, page FROM account_export_pages
      WHERE expires_at <= (clock_timestamp() AT TIME ZONE 'UTC')
      ORDER BY expires_at LIMIT 1000 FOR UPDATE SKIP LOCKED
    )
    """).num_rows
  end
end
