defmodule Mix.Tasks.Test.Parallel do
  @shortdoc "Run the test suite in four local database partitions"
  @moduledoc """
  Runs the same non-distributed suite as `mix test`, using the existing CI
  partitioning with four databases owned by this worktree. The shaping CPU
  budget runs once after the four partitions finish. Accepts `--seed` and
  `--warnings-as-errors`. With `--with-harness-timing`, the scheduling
  benchmark runs once in a separate VM after all four partitions pass,
  while the database namespace is still leased.

      mix test.parallel
      mix test.parallel --seed 345287

  Each VM runs without distribution, as in CI, with one quarter of the available
  schedulers (at least one). Its sandbox pool scales with that allocation, with
  a floor of four connections for startup and tests that hold concurrent checkouts.
  Compilation completes before the workers start. Each partition's output is
  saved under a unique temporary directory; failures print their full output
  and cause this task to fail after all partitions have finished.

  The default database prefix is derived from the worktree path. Override it
  with `MIX_TEST_DATABASE_PREFIX` to use another explicitly owned namespace.
  `MIX_TEST_PARTITION` remains the numeric shard selector, never a namespace.
  A namespace lock refuses overlapping runs against the same four databases.
  If a VM is killed without cleanup, inspect its recorded owner before
  removing the lock directory printed by the refusal.
  Use `mix test.distributed` for peer-node tests. `mix test.plumbline` uses
  this runner to measure combined line coverage across all ordinary tests.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {timing?, options} = Keyword.pop(validate!(args), :with_harness_timing, false)
    args = OptionParser.to_argv(options)

    with_database_lease(fn prefix ->
      run_partitions(args, prefix, 4, false)
      timing_checks(args, prefix, timing?)
    end)
  end

  @doc """
  Runs the complete ordinary selection under an existing database lease.
  Returns a fresh directory of verified exports for `mix test.coverage`.
  The CPU and scheduling checks run without coverage instrumentation.
  """
  @spec coverage!(prefix :: String.t(), args :: [String.t()]) :: Path.t()
  def coverage!(prefix, args) do
    options = validate!(args)
    args = ["--seed", to_string(Keyword.get(options, :seed, 0)), "--warnings-as-errors"]
    count = if System.get_env("MIX_TEST_SERIAL") == "1", do: 1, else: 4
    directory = run_partitions(args, prefix, count, true)
    verify_exports!(directory, count)
    timing_checks(args, prefix, options[:with_harness_timing])
    directory
  end

  defp timing_checks(args, prefix, harness?) do
    run_timing("shaping", args, prefix)
    if harness?, do: run_timing("harness", args, prefix)
  end

  defp verify_exports!(directory, count) do
    expected = for index <- 1..count, do: "#{index}.coverdata"

    unless Enum.sort(File.ls!(directory)) == expected and
             Enum.all?(expected, &valid_export?(Path.join(directory, &1))) do
      Mix.raise("Missing, empty or unexpected coverage exports in #{directory}")
    end
  end

  defp valid_export?(path) do
    match?({:ok, %File.Stat{type: :regular, size: n}} when n > 0, File.lstat(path))
  end

  @doc "Leases the worktree test databases for a single coordinator, including its child VMs."
  @spec with_database_lease(callback :: (String.t() -> result)) :: result when result: var
  def with_database_lease(callback) do
    prefix = database_prefix!()
    lock = lock!(prefix)

    try do
      callback.(prefix)
    after
      File.rm_rf!(lock)
    end
  end

  defp run_partitions(args, prefix, count, cover?) do
    Mix.Task.run("compile", ["--warnings-as-errors"])

    run_id = "#{System.pid()}-#{System.system_time(:microsecond)}"
    directory = Path.join(System.tmp_dir!(), "ixway-tests-#{run_id}")
    File.mkdir!(directory)
    coverage = if cover?, do: Path.join(directory, "cover")
    if coverage, do: File.mkdir!(coverage)

    run = %{directory: directory, coverage: coverage, count: count, prefix: prefix}

    {label, finished} =
      if count == 1,
        do: {"one partition", "The partition command"},
        else: {"four partitions", "All four partition commands"}

    Mix.shell().info("Running #{label}; database prefix: #{prefix}; logs: #{directory}")

    started = System.monotonic_time(:millisecond)

    results =
      1..count
      |> Task.async_stream(&partition(&1, args, run),
        max_concurrency: count,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, result} ->
          result

        {:exit, reason} ->
          Mix.shell().error("Test partition process exited: #{inspect(reason)}")
          1
      end)

    elapsed = System.monotonic_time(:millisecond) - started

    Mix.shell().info("#{finished} finished in #{Float.round(elapsed / 1000, 2)}s")

    unless Enum.all?(results, &(&1 == 0)),
      do: Mix.raise("Test partition failed; see #{directory}")

    coverage
  end

  defp partition(index, args, run) do
    schedulers = max(div(System.schedulers_online(), run.count), 1)
    selection = if run.count == 1, do: ~w(--export-coverage 1), else: ~w(--partitions 4)
    flags = if run.coverage, do: ["--cover" | args], else: args

    command =
      [
        "--erl",
        "+S #{schedulers}:#{schedulers}",
        "-S",
        "mix",
        "test",
        "--exclude",
        "shaping_timing"
      ] ++
        selection ++ flags

    {output, status} =
      System.cmd("elixir", command,
        env: [
          {"MIX_ENV", "test"},
          {"MIX_TEST_PARTITION", to_string(index)},
          {"MIX_TEST_DATABASE_PREFIX", run.prefix},
          {"MIX_TEST_COVERAGE_DIR", run.coverage}
        ],
        stderr_to_stdout: true
      )

    path = Path.join(run.directory, "partition-#{index}.log")
    File.write!(path, output)

    if passed?(status, output) and coverage_complete?(run.coverage, output) do
      summary =
        output
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, ["Finished in", "Result:"]))
        |> Enum.join("; ")

      Mix.shell().info("Partition #{index}: #{summary} (#{path})")
      0
    else
      Mix.shell().error("Partition #{index} failed (#{path}):\n#{output}")
      1
    end
  end

  defp coverage_complete?(nil, _output), do: true

  # OTP can export zero hits for a reloaded module and still exit successfully.
  # The warning is the only sign of the lost counts in the child process.
  defp coverage_complete?(_directory, output) do
    nonempty?(output) and
      not Regex.match?(~r/Module [^\r\n]+: Failed to collect coverage information\./, output)
  end

  defp run_timing(kind, args, prefix) do
    Mix.shell().info("Running #{kind} timing alone on partition 1's database")

    history_dir =
      Path.join(System.get_env("TEMPER_HISTORY_DIR", ".temper/local"), "#{kind}-timing")

    {output, status} =
      System.cmd("elixir", ["-S", "mix", "test.#{kind}_timing" | args],
        env: [
          {"MIX_ENV", "test"},
          {"MIX_TEST_PARTITION", "1"},
          {"MIX_TEST_DATABASE_PREFIX", prefix},
          {"TEMPER_HISTORY_DIR", history_dir}
        ],
        stderr_to_stdout: true
      )

    IO.write(output)

    unless passed?(status, output) and nonempty?(output),
      do: Mix.raise("#{String.capitalize(kind)} timing failed (exit #{status})")
  end

  # A VM stopped before test_helper installs the Unix signal disposition can
  # still exit zero. Both child commands run the project's ExUnit CLI formatter.
  defp passed?(status, output),
    do:
      status == 0 and Regex.match?(~r/^(?:\e\[[0-9;]*m)*Result: \d+ (?:passed|tests)\b/m, output)

  defp nonempty?(output),
    do: Regex.match?(~r/^(?:\e\[[0-9;]*m)*Result: [1-9]\d* passed\b/m, output)

  defp database_prefix! do
    worktree = :crypto.hash(:sha256, File.cwd!()) |> Base.encode16(case: :lower)

    prefix =
      System.get_env("MIX_TEST_DATABASE_PREFIX", "ixway_test_#{String.slice(worktree, 0, 12)}_")

    unless Regex.match?(~r/\A[a-z][a-z0-9_]{0,54}\z/, prefix),
      do:
        Mix.raise(
          "MIX_TEST_DATABASE_PREFIX must be a lowercase database prefix of 1..55 characters"
        )

    prefix
  end

  defp lock!(prefix) do
    # The lock is shared across worktrees if an explicit prefix is reused.
    identity = "#{System.get_env("PGPORT", "5432")}:#{prefix}"
    digest = :crypto.hash(:sha256, identity) |> Base.encode16(case: :lower)
    directory = Path.join(System.tmp_dir!(), "ixway-tests-lock-#{String.slice(digest, 0, 16)}")

    case File.mkdir(directory) do
      :ok ->
        File.write!(
          Path.join(directory, "owner"),
          "pid=#{System.pid()}\nworktree=#{File.cwd!()}\nprefix=#{prefix}\n"
        )

        directory

      {:error, :eexist} ->
        Mix.raise(
          "Test databases are already leased; inspect #{directory}/owner before removing a stale lock"
        )

      {:error, reason} ->
        Mix.raise("Cannot lease test databases: #{inspect(reason)}")
    end
  end

  defp validate!(args) do
    if Mix.env() != :test, do: Mix.raise("Run test.parallel in MIX_ENV=test")

    case OptionParser.parse(args,
           strict: [seed: :integer, warnings_as_errors: :boolean, with_harness_timing: :boolean]
         ) do
      {options, [], []} ->
        options

      _unsupported ->
        Mix.raise(
          "test.parallel accepts --seed, --warnings-as-errors and --with-harness-timing; " <>
            "use mix test for focused runs, coverage, or other options"
        )
    end
  end
end
