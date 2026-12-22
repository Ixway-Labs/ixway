defmodule Mix.Tasks.Ixway.Demo do
  @shortdoc "Builds a deterministic fictional company in an owned offline demo database"
  @moduledoc """
  Plans or replays the fictional company without calling model providers.

      MIX_ENV=test mix ixway.demo --dry-run
      MIX_ENV=test mix ixway.demo --database ixway_demo_showcase --receipt /tmp/demo.json
      MIX_ENV=test mix ixway.demo --database ixway_demo_showcase --receipt /tmp/demo-rerun.json

  `--dry-run` describes the catalog without starting Ixway or touching a database.
  A replay requires an explicit `ixway_demo_…` database name on local Postgres.
  The task creates and migrates a new database, or resumes a database with a
  matching ownership manifest. An existing database without that manifest is
  refused before migrations. It never resets or deletes a database.

  Options: `--anchor` (ISO 8601 UTC instant), `--days` (1–90, default 14),
  `--cycles` (1–10, default 2), `--receipt` (JSON file), `--dry-run`.
  Fresh windows default to today’s UTC midnight so authored sessions have settled.
  Omit `--anchor` when resuming to reuse the persisted dataset clock. Extraction
  refuses an explicitly recent window until every owned session has settled.
  `--extract` runs the exact fixture backend; `--showcase` also provisions
  normal accounts, scans and disabled topology. `--serve` prepares that
  showcase and serves it read-only on IPv4 loopback (`--port`, default 4018).
  `--credentials` selects the private local password file, separate from receipts.

  Use the test build so a running development gateway's code is not replaced.
  This task selects its own database; it does not populate the ordinary test
  database. Automatic queues, model dispatch and embeddings remain disabled.
  The resulting data and fixture labels are synthetic and its models unpriced.
  This does not qualify real gateway routing, extraction accuracy or model quality.
  """

  use Mix.Task

  alias Ecto.Adapters.Postgres

  alias Ixway.Demo.{
    Analytics,
    Catalog,
    Extraction,
    IllustrativeSpend,
    Replay,
    Safety,
    Showcase,
    Topology
  }

  alias Ixway.Observe.{Chain, RequestRecord}
  alias Ixway.Repo

  @switches [
    database: :string,
    anchor: :string,
    days: :integer,
    cycles: :integer,
    receipt: :string,
    dry_run: :boolean,
    extract: :boolean,
    showcase: :boolean,
    serve: :boolean,
    port: :integer,
    credentials: :string
  ]

  @impl Mix.Task
  def run(argv) do
    opts = options!(argv)

    if opts[:dry_run] do
      opts
      |> preview(opts[:anchor] || Catalog.default_anchor())
      |> Map.put(:dry_run, true)
      |> write_report(opts[:receipt])
    else
      replay!(opts)
    end
  end

  @doc false
  def run_fresh(argv) do
    opts = options!(argv)

    if opts[:dry_run] == true or opts[:serve] == true,
      do: Mix.raise("A fresh-copy reset requires a finite import, without --dry-run or --serve")

    replay!(Keyword.put(opts, :require_new, true))
  end

  defp preview(opts, anchor) do
    sessions = Catalog.sessions(anchor: anchor, days: opts[:days], cycles: opts[:cycles])

    %{
      dataset_id: Catalog.dataset_id(),
      catalog_version: Catalog.version(),
      catalog_sha256: Catalog.fingerprint(),
      anchored_at: anchor,
      window_start: DateTime.add(anchor, -opts[:days] * 86_400, :second),
      database: opts[:database],
      evidence_origin: "synthetic_fixture_replay",
      employees: length(Catalog.employees()),
      sessions: length(sessions),
      story_turns: Enum.sum(Enum.map(sessions, &length(&1.turns))),
      days: opts[:days],
      cycles: opts[:cycles],
      provider_calls: 0,
      costs: "UNPRICED — synthetic usage; no provider invoice",
      profile: if(opts[:showcase], do: "showcase", else: "replay"),
      fixture_extraction: opts[:extract] == true
    }
  end

  @doc false
  def options!(argv) do
    {opts, rest} = OptionParser.parse!(argv, strict: @switches)
    if rest != [], do: Mix.raise("Unexpected positional arguments")

    opts = opts |> Keyword.put_new(:days, 14) |> Keyword.put_new(:cycles, 2)
    validate_generation_options!(opts)
    opts = phase_options!(opts)
    validate_receipt_destination!(opts)
    opts = parse_anchor!(opts)
    if opts[:anchor], do: preview(opts, opts[:anchor])
    opts
  end

  defp validate_generation_options!(opts) do
    if opts[:days] not in 1..90, do: Mix.raise("--days must be between 1 and 90")
    if opts[:cycles] not in 1..10, do: Mix.raise("--cycles must be between 1 and 10")

    if opts[:dry_run] != true and is_nil(opts[:database]),
      do: Mix.raise("Supply --database ixway_demo_<name>, or use --dry-run")
  end

  defp phase_options!(opts) do
    if opts[:port] && opts[:port] not in 1024..65_535,
      do: Mix.raise("--port must be between 1024 and 65535")

    if opts[:port] && opts[:serve] != true, do: Mix.raise("--port requires --serve")
    opts = if opts[:serve], do: Keyword.put(opts, :showcase, true), else: opts

    if opts[:showcase] && opts[:days] > 31,
      do: Mix.raise("--showcase and --serve support at most 31 days for the efficiency scan")

    if opts[:showcase], do: Keyword.put(opts, :extract, true), else: opts
  end

  defp validate_receipt_destination!(opts) do
    if opts[:receipt] && same_destination?(opts[:receipt], credential_path(opts)),
      do: Mix.raise("--receipt must not overwrite the private credential file")
  end

  defp credential_path(opts) do
    Path.expand(
      opts[:credentials] ||
        Path.join(System.tmp_dir!(), "ixway-demo-#{opts[:database]}-credentials.json")
    )
  end

  defp same_destination?(left, right) do
    Path.expand(left) == Path.expand(right) or same_file?(left, right) or
      (Path.basename(left) == Path.basename(right) and
         same_file?(Path.dirname(left), Path.dirname(right)))
  end

  defp same_file?(left, right) do
    case {File.stat(left), File.stat(right)} do
      {{:ok, a}, {:ok, b}} -> a.inode == b.inode and a.major_device == b.major_device
      _ -> false
    end
  end

  defp parse_anchor!(opts) do
    case opts[:anchor] do
      nil ->
        opts

      value ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, 0} ->
            Keyword.put(opts, :anchor, datetime)

          _ ->
            Mix.raise(
              "--anchor must be an ISO 8601 UTC instant, for example 2026-10-19T00:00:00Z"
            )
        end
    end
  end

  defp replay!(opts) do
    if Mix.env() != :test,
      do: Mix.raise("Use MIX_ENV=test to avoid recompiling a running development gateway")

    :ok = checked!(Safety.configure(database: opts[:database]))

    Application.put_env(:ixway, :demo_credentials_path, credential_path(opts))

    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    config = Application.fetch_env!(:ixway, Repo)
    opts = resolve_new_clock!(opts, config)

    manifest = [
      dataset_id: Catalog.dataset_id(),
      anchored_at: opts[:anchor],
      specification: specification(opts)
    ]

    require_new? = opts[:require_new] == true

    existing? =
      case Postgres.storage_up(config) do
        :ok ->
          false

        {:error, :already_up} when require_new? ->
          Mix.raise("Fresh-copy destination already exists; choose a new demo database")

        {:error, :already_up} ->
          true

        {:error, _reason} ->
          Mix.raise("Could not create the owned local demo database")
      end

    checked!(Safety.with_run_lock(fn -> import!(opts, manifest, existing?) end))
  end

  defp resolve_new_clock!(opts, config) do
    case Postgres.storage_status(config) do
      :up ->
        opts

      :down ->
        opts = Keyword.put_new(opts, :anchor, Catalog.default_anchor())
        preview(opts, opts[:anchor])
        opts

      {:error, _reason} ->
        Mix.raise("Could not inspect the selected local demo database")
    end
  end

  defp import!(opts, manifest, existing?) do
    {:ok, context, _apps} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        # Existing data is checked before any migration can change it.
        if existing?,
          do: checked!(Safety.authorize_seed(Keyword.put(manifest, :existing_only, true)))

        Ecto.Migrator.run(repo, :up, all: true, log: false)
        checked!(Safety.authorize_seed(manifest))
      end)

    preview = preview(opts, context.anchored_at)
    {:ok, _apps} = Application.ensure_all_started(:ixway)
    started = System.monotonic_time(:millisecond)
    report = checked!(Replay.run(context))
    phases = phases!(context, report, opts)
    chain = Chain.verify()

    unless chain.ok? and chain.rows == report.requests,
      do: Mix.raise("Demo ledger qualification failed: #{inspect(chain)}")

    preview
    |> Map.merge(report)
    |> Map.merge(phases)
    |> Map.put(:ledger_integrity, chain)
    |> Map.put(:duration_ms, System.monotonic_time(:millisecond) - started)
    |> Map.put(:source, source())
    |> Map.put(:remaining_stages, remaining_stages(opts))
    |> write_report(opts[:receipt])

    if opts[:serve] do
      serving = checked!(Showcase.start(context, opts[:port] || 4018))
      Mix.shell().info("Fictional local showcase: #{serving.url} (read-only)")
      Process.sleep(:infinity)
    end
  end

  defp remaining_stages(opts) do
    [
      if(!opts[:extract], do: "fixture extraction"),
      if(!opts[:showcase], do: "configured account personas, analytics and topology"),
      if(!opts[:serve], do: "loopback browser serving"),
      "rendered walkthrough and full local qualification",
      "loopback gateway rehearsal"
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp specification(opts) do
    %{"days" => opts[:days], "cycles" => opts[:cycles], "catalog_sha256" => Catalog.fingerprint()}
    |> then(fn spec ->
      if opts[:showcase], do: Map.put(spec, "profile", "showcase"), else: spec
    end)
    |> then(fn spec ->
      if opts[:extract], do: Map.put(spec, "extraction", "fixture-v2"), else: spec
    end)
  end

  defp phases!(context, report, opts) do
    extraction =
      if opts[:extract],
        do: checked!(Extraction.run(context, report)),
        else: %{status: "not_requested"}

    analytics =
      if opts[:showcase],
        do: checked!(Analytics.run(context, report)),
        else: %{status: "requires_showcase_accounts"}

    topology =
      if opts[:showcase],
        do: checked!(Topology.install(context)),
        else: %{status: "not_requested"}

    spend = IllustrativeSpend.compute(Repo.all(RequestRecord))
    %{extraction: extraction, analytics: analytics, illustrative_spend: spend, topology: topology}
  end

  defp checked!(:ok), do: :ok
  defp checked!({:ok, result}), do: result
  defp checked!({:error, reason}), do: Mix.raise("Demo replay refused: #{inspect(reason)}")

  defp source do
    {revision, revision_status} = System.cmd("git", ["rev-parse", "HEAD"], stderr_to_stdout: true)

    {changes, changes_status} =
      System.cmd("git", ["status", "--porcelain"], stderr_to_stdout: true)

    %{
      revision: if(revision_status == 0, do: String.trim(revision), else: nil),
      dirty: if(changes_status == 0, do: String.trim(changes) != "", else: nil)
    }
  end

  defp write_receipt!(path, report) do
    temporary = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {:ok, io} = File.open(temporary, [:write, :exclusive])

    try do
      File.chmod!(temporary, 0o600)
      :ok = IO.binwrite(io, Jason.encode!(report, pretty: true) <> "\n")
      File.close(io)
      File.rename!(temporary, path)
    after
      File.close(io)
      File.rm(temporary)
    end
  end

  defp write_report(report, path) do
    if path do
      write_receipt!(path, report)
      Mix.shell().info("Demo receipt: #{Path.expand(path)}")
    end

    report
    |> Map.drop([:request_ids, :session_ids])
    |> Jason.encode!(pretty: true)
    |> Mix.shell().info()
  end
end
