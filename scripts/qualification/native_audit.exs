# Executed inside the exact clean product-core checkout, never the target node.
# The source product owns canonicalization and chain verification.
{:ok, _} = Application.ensure_all_started([:ecto_sql, :postgrex])
capture = System.fetch_env!("IXBENCH_CAPTURE") |> File.read!() |> Jason.decode!()
url = System.fetch_env!("IXBENCH_NATIVE_DATABASE_URL")

ssl =
  if capture["manifest"]["scope"] == "aws_staging" do
    host = URI.parse(url).host
    ^host = get_in(capture, ["deployment", "topology", "database_binding", "Endpoint", "Address"])

    [
      ssl: [
        verify: :verify_peer,
        cacertfile: System.fetch_env!("IXBENCH_NATIVE_RDS_CA"),
        server_name_indication: String.to_charlist(host),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  else
    []
  end

{:ok, repo} =
  Ixway.Repo.start_link(
    [
      url: url,
      pool: DBConnection.ConnectionPool,
      pool_size: 1,
      log: false,
      parameters: [default_transaction_read_only: "on"]
    ] ++ ssl
  )

try do
  sql = fn statement, params ->
    Ecto.Adapters.SQL.query!(Ixway.Repo, statement, params, log: false)
  end

  %{rows: [[false, false, false, "on"]]} =
    sql.(
      "SELECT r.rolsuper,r.rolbypassrls,(has_table_privilege(current_user,'gateway_requests','INSERT,UPDATE,DELETE') OR has_table_privilege(current_user,'usage_receipts','INSERT,UPDATE,DELETE')),current_setting('transaction_read_only') FROM pg_roles r WHERE r.rolname=current_user",
      []
    )

  if capture["manifest"]["scope"] == "aws_staging" do
    %{rows: [[true]]} = sql.("SELECT ssl FROM pg_stat_ssl WHERE pid=pg_backend_pid()", [])
  end

  chain = Ixway.Observe.Chain.verify()
  expected = get_in(capture, ["cohort", "rows"]) || []
  ids = Enum.map(expected, &Ecto.UUID.dump!(&1["request_id"]))

  %{rows: receipts} =
    sql.("SELECT payload,digest FROM usage_receipts WHERE id=ANY($1::uuid[])", [ids])

  mismatches =
    abs(length(receipts) - length(expected)) +
      Enum.count(receipts, fn [payload, digest] ->
        Ixway.Management.Canonical.digest(payload) != digest
      end)

  audit = %{
    "chain_ok" => chain.ok?,
    "chain_rows" => chain.rows,
    "chain_findings" => length(chain.findings),
    "unverifiable" => length(chain.unverifiable),
    "receipt_digest_mismatches" => mismatches
  }

  candidate = capture["manifest"]["candidate"]

  report = %{
    "candidate" => candidate,
    "ownership" => capture["ownership"],
    "scenario_ids" => [System.fetch_env!("IXBENCH_NATIVE_SCENARIO")],
    "qualification_assertions" => %{},
    "native_audit" => %{"candidate" => candidate, "audit" => audit}
  }

  File.write!(System.fetch_env!("IXBENCH_NATIVE_REPORT"), Jason.encode!(report))
after
  Supervisor.stop(repo)
end
