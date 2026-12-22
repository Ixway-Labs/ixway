defmodule Mix.Tasks.Ixway.Fleet.Calibrate do
  @shortdoc "Validates offline engine measurements and prints a fleet profile proposal"

  @moduledoc """
  Imports measured engine phase timings without starting Ixway or calling a
  model provider. The output is a proposal; it never updates topology or turns
  on placement. Review and save through Fleet's calibration panel.

      mix ixway.fleet.calibrate --input measurements.json
      mix ixway.fleet.calibrate --input measurements.json --out proposal.json

  Run it from a source checkout. It compiles that checkout, so do not run it
  in a checkout that a running server was built from. This task requires only
  `app.config`, not `app.start`, so it does not become another job node.

  The input is at most 1 MiB and follows `Ixway.Fleet.Calibration`'s v1 schema.
  `--max-age-days` is optional (1..30, default 7). A small or unrepresentative
  corpus produces visible warnings, and stale proposals retain their original
  measurement dates. The command does not claim an improvement over declared
  order: that needs a matched live comparison on the deployment.

  Without `--out`, the task prints JSON. Output files must not already exist.
  No credentials, prompts or generated bodies belong in the measurement file.
  """

  use Mix.Task

  alias Ixway.Fleet.Calibration

  @requirements ["app.config"]
  @switches [input: :string, out: :string, max_age_days: :integer]

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: @switches)
    if rest != [], do: Mix.raise("Unexpected positional arguments")
    path = opts[:input] || Mix.raise("--input is required")
    days = opts[:max_age_days] || 7
    unless days in 1..30, do: Mix.raise("--max-age-days must be between 1 and 30")
    input = read_input!(path)

    case Calibration.propose(input, max_age_seconds: days * 24 * 60 * 60) do
      {:ok, proposal} -> write_proposal!(proposal, opts[:out])
      {:error, message} -> Mix.raise(message)
    end
  end

  defp read_input!(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} ->
        if size > Calibration.max_bytes(), do: Mix.raise("Measurement file exceeds byte limit")

      {:ok, _stat} ->
        Mix.raise("Measurement input must be a regular file")

      {:error, _reason} ->
        Mix.raise("Could not open measurement file")
    end

    case File.open(path, [:read, :binary], &IO.binread(&1, Calibration.max_bytes() + 1)) do
      {:ok, input} when is_binary(input) -> input
      {:ok, :eof} -> Mix.raise("Measurement file is empty")
      {:ok, {:error, _reason}} -> Mix.raise("Could not read measurement file")
      {:error, _reason} -> Mix.raise("Could not open measurement file")
    end
  end

  defp write_proposal!(proposal, nil),
    do: Mix.shell().info(Jason.encode!(proposal, pretty: true))

  defp write_proposal!(proposal, path) do
    case File.write(path, Jason.encode!(proposal, pretty: true) <> "\n", [:exclusive]) do
      :ok -> Mix.shell().info("Wrote offline fleet calibration proposal")
      {:error, :eexist} -> Mix.raise("Output file already exists")
      {:error, _reason} -> Mix.raise("Could not write proposal file")
    end
  end
end
