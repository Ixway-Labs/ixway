defmodule Ixway.SharedRuntime.InferenceService do
  @moduledoc """
  Opt-in mTLS text-chat listener for assigned tenants. A trusted composition
  selects `{:shared_inference, options}` and supplies restricted `:database`
  (reader) and `:writer_database` connections, listener certificates and the
  adapter and the independently enrolled `:database_lineage`. Refresh each assignment with `KeyAuthority.refresh/1` using the
  `:inference_snapshot` purpose. Serving never starts the isolated tree.
  """
  use Supervisor
  alias Ixway.SharedRuntime.{Context, InferenceSlots, KeyAuthority, ReadService}
  alias IxwayWeb.SharedInferenceEndpoint

  defmodule Writer do
    @moduledoc "Restricted claim and settlement pool for the shared inference workers."
    use Ecto.Repo, otp_app: :ixway, adapter: Ecto.Adapters.Postgres
  end

  @doc "Starts the shared inference listener with the assigned storage and concurrency limits."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    adapter = Keyword.fetch!(opts, :adapter)
    identity = Keyword.take(opts, [:cell_id, :boot_id, :max_assignments])
    assignments = Keyword.fetch!(identity, :max_assignments)
    slots = Keyword.fetch!(opts, :max_inflight_per_tenant)
    listen = Keyword.fetch!(opts, :listener)

    true =
      Context.compatible(adapter) == :ok and function_exported?(adapter, :provider_credential, 3)

    true = assignments in 1..1024 and slots in 1..1024 and assignments * slots <= 4096

    runtime = %{
      adapter: adapter,
      cell_id: Keyword.fetch!(identity, :cell_id),
      boot_id: Keyword.fetch!(identity, :boot_id)
    }

    reader = database(Keyword.fetch!(opts, :database))
    writer = database(Keyword.fetch!(opts, :writer_database))
    lineage = Keyword.fetch!(opts, :database_lineage)
    true = reader[:username] != writer[:username]

    tls = [
      cacertfile: Keyword.fetch!(listen, :cacertfile),
      verify: :verify_peer,
      fail_if_no_peer_cert: true
    ]

    listener = Keyword.take(listen, [:ip, :port, :certfile, :keyfile])
    upstream_tls = Keyword.take(opts, [:cacertfile]) ++ [verify: :verify_peer]

    children = [
      {ReadService.Repo, reader},
      {Writer, writer},
      %{
        id: InferenceSlots,
        start:
          {__MODULE__, :start_slots,
           [assignments, slots, reader[:username], writer[:username], lineage]}
      },
      {KeyAuthority,
       identity ++
         [
           adapter: adapter,
           repo: ReadService.Repo,
           max_keys: Keyword.fetch!(opts, :max_keys),
           snapshot_purpose: :inference_snapshot
         ]},
      Supervisor.child_spec(
        {Task.Supervisor, name: __MODULE__.Workers, max_children: assignments * slots},
        id: :workers
      ),
      Supervisor.child_spec(
        {Task.Supervisor, name: __MODULE__.Pending, max_children: assignments * slots},
        id: :pending
      ),
      {Finch,
       name: __MODULE__.Finch,
       pools: %{default: [size: slots, conn_opts: [transport_opts: upstream_tls]]}},
      {Bandit,
       listener ++
         [
           scheme: :https,
           plug: {SharedInferenceEndpoint, runtime},
           thousand_island_options: [transport_options: tls]
         ]}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp database(opts) do
    true =
      Enum.all?(
        [:hostname, :database, :username, :password],
        &(is_binary(opts[&1]) and opts[&1] != "")
      )

    Keyword.take(opts, [:hostname, :port, :database, :username, :password, :pool_size, :ssl])
  end

  @doc false
  @spec start_slots(
          assignments :: pos_integer(),
          slots :: pos_integer(),
          reader_role :: String.t(),
          writer_role :: String.t(),
          lineage :: String.t()
        ) :: GenServer.on_start()
  def start_slots(assignments, slots, reader_role, writer_role, lineage) do
    with {:ok, ^lineage} <- posture(ReadService.Repo, reader_role),
         {:ok, ^lineage} <- posture(Writer, writer_role) do
      InferenceSlots.start_link({assignments, slots, lineage})
    else
      _ -> {:error, :restricted_inference_storage_required}
    end
  end

  defp posture(repo, role) do
    sql = """
    SELECT session_user::text=$1 AND ixway_scope.inference_role_ready($2), ixway_scope.inference_lineage()
    """

    case repo.query(sql, [role, repo == Writer], log: false) do
      {:ok, %{rows: [[true, lineage]]}} when is_binary(lineage) -> {:ok, lineage}
      _ -> {:error, :restricted_inference_storage_required}
    end
  end
end
