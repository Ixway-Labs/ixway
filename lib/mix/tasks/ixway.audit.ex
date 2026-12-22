defmodule Mix.Tasks.Ixway.Audit do
  @shortdoc "Bounded observation audit with explicit scope and incomplete coverage"
  @moduledoc """
  Runs all applicable checks, each in a bounded read-only transaction.

      mix ixway.audit --since 2026-09-01 --strict --output audit.json
      mix ixway.audit --since 2026-09-01 --resume audit.json --output resumed.json

  `--check <stable-id>` may be repeated for diagnostics; omitted checks remain
  not-run, never green. `--check-timeout-ms` defaults to 30000,
  `--statement-timeout-ms` to 10000 and `--run-timeout-ms` to 300000.
  Resumes are historical check intervals, not a fresh readiness certification.
  A fresh all-check run is required for OK. `--json` prints the full record.
  Global checks retain global scope even with --since. Queue/plugins are
  disabled before boot; do not compile beneath a running development gateway.
  """
  use Mix.Task
  alias Ixway.Audit

  defp parse_args!(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [
          since: :string,
          strict: :boolean,
          detail: :boolean,
          json: :boolean,
          output: :string,
          resume: :string,
          check: :keep,
          check_timeout_ms: :integer,
          statement_timeout_ms: :integer,
          run_timeout_ms: :integer
        ]
      )

    if rest != [] or invalid != [], do: Mix.raise("unsupported audit argument")
    since = Mix.Ixway.parse_since!(opts[:since])

    for {name, max} <- [
          check_timeout_ms: 300_000,
          statement_timeout_ms: 300_000,
          run_timeout_ms: 3_600_000
        ],
        value = opts[name],
        not (is_integer(value) and value in 1..max),
        do: Mix.raise("invalid #{name}")

    previous = if opts[:resume], do: resume!(opts[:resume])
    only = Keyword.get_values(opts, :check)
    if only -- Enum.map(Audit.checks(), & &1.id) != [], do: Mix.raise("unknown audit check")
    {opts, since, previous, only}
  end

  @impl true
  def run(args) do
    {opts, since, previous, only} = parse_args!(args)
    Application.load(:ixway)

    oban =
      Application.get_env(:ixway, Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    run_opts = opts |> Keyword.drop([:check, :resume]) |> Keyword.put(:resume, previous)
    run_opts = if only == [], do: run_opts, else: Keyword.put(run_opts, :only, only)

    run_opts =
      if opts[:output],
        do: Keyword.put(run_opts, :checkpoint, &write_record!(opts[:output], &1)),
        else: run_opts

    result = Audit.run(since, run_opts)
    json = Jason.encode!(result, pretty: true)
    if opts[:output], do: write_record!(opts[:output], result)
    if opts[:json], do: Mix.shell().info(json), else: print(result)
    if opts[:strict] == true and not result.ok, do: exit({:shutdown, 1})
  rescue
    error in ArgumentError -> Mix.raise(Exception.message(error))
  end

  @doc "Legacy descriptive findings API; use Audit.run/2 for bounded completion evidence."
  @spec findings(since :: DateTime.t() | nil, opts :: keyword()) :: [{String.t(), [String.t()]}]
  def findings(since \\ nil, opts \\ []), do: Audit.findings(since, opts)

  defp resume!(path) do
    with {:ok, body} <- Ixway.BoundedFile.read(path, 16_777_216),
         {:ok, %{} = record} <- Jason.decode(body),
         do: record,
         else: (_ -> Mix.raise("invalid or oversized audit resume file"))
  end

  defp write_record!(path, record) do
    temporary = path <> ".#{System.unique_integer([:positive])}.tmp"
    File.write!(temporary, Jason.encode!(record, pretty: true) <> "\n", [:exclusive])
    File.rename!(temporary, path)
  end

  defp print(result) do
    Enum.each(result.checks, fn check ->
      label =
        if check.status == "complete" and check.findings != [], do: "FLAG", else: check.status

      Mix.shell().info("  #{label}  #{check.name} — #{check.scope}")
      Enum.each(check.findings ++ check.unverifiable, &Mix.shell().info("    #{&1}"))
      Enum.each(check.notes, &Mix.shell().info("    note: #{&1}"))
      if check.reason, do: Mix.shell().info("    #{check.reason}")
    end)

    Mix.shell().info(
      if result.ok,
        do: "audit OK — fresh, complete applicable checks; no findings or coverage gaps",
        else:
          "audit NOT PASSING — inspect findings, coverage gaps, incomplete checks or historical resumed intervals"
    )
  end
end
