defmodule Mix.Tasks.Ixway.Demo.Observed do
  @shortdoc "Runs the isolated observed-work offline rehearsal; never calls a provider"
  @moduledoc """
      MIX_ENV=test PGPORT=55439 mix ixway.demo.observed --database ixway_observed_demo --root /tmp/observed-demo

  An operator can select a local daemon with `--docker-socket /absolute/path`.
  Requires a fresh database and output directory. Preserves every failed run.
  Uses the locked native Lemieux dependency, real tools, a loopback upstream protocol mock and
  ordinary Ixway observation workers. Port 4018 is never used. This task has no
  live or force mode.
  """
  use Mix.Task
  alias Ecto.Adapters.Postgres
  alias Ixway.Demo.Observed.{Profile, Rehearsal}
  alias Ixway.Repo
  @impl true
  def run(args) do
    Logger.configure(level: :warning)
    opts = options(args)
    root = Path.expand(opts[:root])
    if File.exists?(root), do: Mix.raise("destination exists; retain it and select a fresh run")
    container = container_opts(opts[:docker_socket])
    Profile.configure(opts[:database])
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    prepare_database(root)
    execute(root, opts[:database], container)
  end

  defp options(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [database: :string, root: :string, docker_socket: :string])

    case {Mix.env(), opts[:database], opts[:root], rest, invalid} do
      {:test, database, root, [], []} when is_binary(database) and is_binary(root) -> opts
      _ -> Mix.raise("MIX_ENV=test, --database and --root are required")
    end
  end

  defp container_opts(nil), do: []

  defp container_opts(path) do
    if Path.type(path) == :absolute and not String.contains?(path, [",", <<0>>, "\n"]),
      do: [docker_host: "unix://" <> path],
      else: Mix.raise("--docker-socket requires an absolute local socket path")
  end

  defp prepare_database(root) do
    case Postgres.storage_up(Repo.config()) do
      :ok -> :ok
      _ -> Mix.raise("database exists or cannot be created; no adoption/overwrite")
    end

    File.mkdir_p!(root)
    File.chmod!(root, 0o700)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(Repo, &Ecto.Migrator.run(&1, :up, all: true, log: false))

    {:ok, _} = Application.ensure_all_started(:ixway)
  end

  defp execute(root, database, container) do
    receipt = Rehearsal.run(root, container)

    File.write!(Path.join(root, "receipt.json"), Jason.encode!(receipt, pretty: true) <> "\n", [
      :exclusive
    ])

    unless receipt.audit.ok and receipt.ledger_chain.ok?,
      do: Mix.raise("offline audit failed; retained receipt contains complete findings")

    Mix.shell().info(
      "Observed offline rehearsal retained at #{root}; #{length(receipt.actual_requests)} gateway requests, zero external provider calls."
    )
  rescue
    error ->
      File.write!(
        Path.join(root, "failure.json"),
        Jason.encode!(
          %{error: Exception.message(error), at: DateTime.utc_now(), database: database},
          pretty: true
        ),
        [:exclusive]
      )

      reraise error, __STACKTRACE__
  end
end
