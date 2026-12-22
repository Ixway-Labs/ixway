defmodule Ixway.SharedRuntime.ReadService do
  @moduledoc """
  Starts the shared, read-only management listener and its boot-local projections.

  A trusted composition selects `{:shared_reads, options}` as the Ixway
  topology. Supply a compiled `:adapter`, `:cell_id`, `:boot_id`,
  `:max_assignments`, `:max_rows`, `:database` (Postgrex options for a
  restricted query login, directly or through a transaction pool), and
  `:listener` (IP, port, certfile, keyfile and
  cacertfile). The listener requires a client certificate. The adapter must
  verify the peer, destination, actor, purpose and current assignment.

  Sample tenant metrics with `Ixway.SharedRuntime.TenantMetrics.sample/3`
  against `Ixway.SharedRuntime.ReadService.Repo` and refresh rates with
  `Ixway.Pricing.TenantTable.refresh/1`. Schedulers must obtain fresh,
  delegated credentials for each sample. Set `:max_keys` to enable the
  boot-local inference key projection and its mTLS credential-check route.
  """
  use Supervisor

  alias Ixway.Pricing.TenantTable
  alias Ixway.Query.TransactionPolicy
  alias Ixway.SharedRuntime.{Context, KeyAuthority, TenantMetrics}
  alias IxwayWeb.SharedReadEndpoint

  defmodule Repo do
    @moduledoc "Restricted query pool for the shared read service."
    use Ecto.Repo, otp_app: :ixway, adapter: Ecto.Adapters.Postgres, read_only: true
  end

  @doc "Starts the restricted read listener and its tenant-scoped projections."
  @spec start_link(options :: keyword()) :: Supervisor.on_start()
  def start_link(options), do: Supervisor.start_link(__MODULE__, options)

  @impl true
  def init(options) do
    identity = Keyword.take(options, [:cell_id, :boot_id, :max_assignments])
    adapter = Keyword.fetch!(options, :adapter)
    db = Keyword.fetch!(options, :database)
    listen = Keyword.fetch!(options, :listener)

    with :ok <- Context.compatible(adapter),
         true <- function_exported?(adapter, :sql_credential, 2),
         true <-
           Enum.all?(
             [:hostname, :database, :username, :password],
             &(is_binary(db[&1]) and byte_size(db[&1]) > 0)
           ),
         true <-
           Enum.all?(
             [:ip, :port, :certfile, :keyfile, :cacertfile],
             &Keyword.has_key?(listen, &1)
           ) do
      database =
        db
        |> Keyword.take([:hostname, :port, :database, :username, :password, :ssl, :pool_size])
        |> Keyword.put(:parameters, application_name: "ixway_shared_query")

      transport = [
        cacertfile: listen[:cacertfile],
        verify: :verify_peer,
        fail_if_no_peer_cert: true
      ]

      listener = Keyword.take(listen, [:ip, :port, :certfile, :keyfile])

      key_options = identity ++ [repo: Repo, adapter: adapter, max_keys: options[:max_keys]]

      key_authority =
        if Keyword.has_key?(options, :max_keys), do: [{KeyAuthority, key_options}], else: []

      runtime = Map.merge(Map.new(identity), %{adapter: adapter, key_check: key_authority != []})

      children =
        [
          {Repo, database},
          %{id: TenantMetrics, start: {__MODULE__, :start_metrics, [identity]}},
          {TenantTable,
           identity ++
             [repo: Repo, adapter: adapter, max_rows: Keyword.fetch!(options, :max_rows)]}
        ] ++
          key_authority ++
          [
            {Bandit,
             listener ++
               [
                 scheme: :https,
                 plug: {SharedReadEndpoint, runtime},
                 thousand_island_options: [transport_options: transport]
               ]}
          ]

      Supervisor.init(children, strategy: :rest_for_one)
    else
      _ -> raise ArgumentError, "invalid shared read service configuration"
    end
  end

  @login_posture """
  SELECT NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole)
     AND current_setting('transaction_read_only') = 'on'
     AND pg_catalog.row_security_active('public.price_rows')
     AND NOT pg_catalog.pg_has_role(current_user, c.relowner, 'MEMBER')
     AND NOT pg_catalog.has_table_privilege(current_user, c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE')
    FROM pg_catalog.pg_roles AS r, pg_catalog.pg_class AS c
   WHERE r.rolname = current_user AND current_user = session_user AND c.oid = 'public.price_rows'::regclass
  """

  @doc false
  @spec start_metrics(identity :: keyword()) :: GenServer.on_start()
  def start_metrics(identity) do
    posture =
      Repo.transact(fn ->
        with :ok <- TransactionPolicy.apply(Repo, 2_000),
             {:ok, %{rows: [[true]]}} <- Repo.query(@login_posture, [], log: false) do
          {:ok, :restricted}
        else
          _ -> {:error, :restricted_pricing_login_required}
        end
      end)

    case posture do
      {:ok, :restricted} -> TenantMetrics.start_link(identity)
      _ -> {:error, :restricted_pricing_login_required}
    end
  end
end
