defmodule Mix.Tasks.Ixway.Demo.Gateway do
  @shortdoc "Qualifies six real gateway requests against a bounded loopback mock in a separate owned database"
  @moduledoc """
  Creates a distinct synthetic wire-rehearsal lane; never adds traffic to a showcase.

      MIX_ENV=test mix ixway.demo.gateway --dry-run
      MIX_ENV=test mix ixway.demo.gateway --database ixway_demo_gateway --receipt /tmp/gateway.json

  The fixed six-case plan makes real local gateway and upstream socket calls.
  Upstream behavior and usage are authored fixtures, not provider measurements.
  Existing traffic is refused, including an interrupted prior run; this first
  qualification does not claim exactly-once network replay or automatic repair.
  Model services, exporters, cron and external routing remain off. Nothing is
  published and no paid model is called. Use the test build to preserve a running
  development gateway's compiled code.
  """
  use Mix.Task
  alias Ecto.Adapters.Postgres
  alias Ixway.Demo.{Catalog, GatewayRehearsal, Safety, Seed}
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary
  alias Ixway.Observe.Chain
  alias Ixway.Repo

  @impl Mix.Task
  def run(argv) do
    opts = options!(argv)
    report = if(opts[:dry_run], do: preview(), else: execute!(opts)) |> Map.put(:source, source())

    if opts[:receipt], do: write_receipt!(opts[:receipt], report)

    Mix.shell().info(Jason.encode!(report, pretty: true))
  end

  @doc false
  def options!(argv) do
    {opts, rest} =
      OptionParser.parse!(argv, strict: [database: :string, receipt: :string, dry_run: :boolean])

    if rest != [], do: Mix.raise("Unexpected positional arguments")

    if opts[:dry_run] != true and is_nil(opts[:database]),
      do: Mix.raise("Supply --database ixway_demo_<new_lane>, or --dry-run")

    opts
  end

  defp preview do
    %{
      dataset_id: Boundary.dataset_id(),
      profile: "gateway-rehearsal",
      lane: Boundary.lane(),
      catalog_sha256: Catalog.fingerprint(),
      planned_cases: Boundary.cases(),
      planned_gateway_requests: 6,
      maximum_stub_calls: 12,
      external_provider_calls: 0,
      evidence_origin: "synthetic_loopback_gateway_rehearsal",
      fresh_traffic_ledger_required: true,
      provenance_trust:
        "existing bounded client assertions, correlated with exact key and receipt"
    }
  end

  defp execute!(opts) do
    if Mix.env() != :test,
      do: Mix.raise("Use MIX_ENV=test to preserve the live development build")

    checked!(Safety.configure(database: opts[:database]))
    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    existing? =
      case Postgres.storage_up(Repo.config()) do
        :ok -> false
        {:error, :already_up} -> true
        _ -> Mix.raise("Could not create the owned local rehearsal database")
      end

    checked!(Safety.with_run_lock(fn -> import!(existing?) end))
  end

  defp import!(existing?) do
    manifest = [dataset_id: Boundary.dataset_id(), specification: Boundary.specification()]

    {:ok, context, _apps} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        if existing?,
          do: checked!(Safety.authorize_seed(Keyword.put(manifest, :existing_only, true)))

        Ecto.Migrator.run(repo, :up, all: true, log: false)
        checked!(Safety.authorize_seed(manifest))
      end)

    {:ok, _} = Application.ensure_all_started(:ixway)
    checked!(Boundary.fresh?())
    checked!(Seed.roster(context))
    receipt = checked!(GatewayRehearsal.run(context))
    chain = Chain.verify()

    unless chain.ok? and chain.rows == 6,
      do: Mix.raise("Rehearsal ledger chain did not reconcile")

    Map.merge(
      preview(),
      Map.merge(receipt, %{
        database: context.database,
        anchored_at: context.anchored_at,
        ledger_integrity: chain
      })
    )
  end

  # The destination is an explicit local operator --receipt argument, never
  # a request value. An exclusive random sibling is made 0600 before writing,
  # then atomically renamed; no partial receipt or credentials enter stdout.
  # sobelow_skip ["Traversal.FileModule"]
  defp write_receipt!(path, report) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {:ok, io} = File.open(temporary, [:write, :exclusive])

    try do
      :ok = File.chmod(temporary, 0o600)
      :ok = IO.binwrite(io, Jason.encode!(report, pretty: true) <> "\n")
      :ok = File.close(io)
      :ok = File.rename(temporary, path)
    after
      File.close(io)
      File.rm(temporary)
    end
  end

  defp source do
    {revision, status} = System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true)

    {changes, changes_status} =
      System.cmd("git", ["status", "--porcelain"], stderr_to_stdout: true)

    %{
      revision: if(status == 0, do: String.trim(revision), else: nil),
      dirty: if(changes_status == 0, do: String.trim(changes) != "", else: nil)
    }
  end

  defp checked!(:ok), do: :ok
  defp checked!({:ok, value}), do: value
  defp checked!({:error, reason}), do: Mix.raise("Gateway rehearsal refused: #{inspect(reason)}")
end
