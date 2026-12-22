defmodule Mix.Tasks.Ixway.Local.Plan do
  @shortdoc "Replay a bounded local capacity packet without inference or application boot"
  @moduledoc """
  Offline only: input assumptions never create a grant or reserve an engine.

      mix ixway.local.plan --packet packet.json --output forecast.json

  Packet keys: profile (calibration v2), subject (finite request envelope),
  arrivals and scenarios. Output retains offered/excluded requests, dependencies,
  unknowns and assumptions. Current owner-scoped planning uses
  `Ixway.LocalInference.Scenario.for_grant/4` in the serving runtime instead.
  """
  use Mix.Task
  alias Ixway.LocalInference.Scenario

  # These paths are explicit local CLI arguments, never an HTTP/model/tool path.
  # Exclusive creation preserves an existing output artifact.
  # sobelow_skip ["Traversal.FileModule"]
  @impl true
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: [packet: :string, output: :string])

    unless (rest == [] and invalid == [] and opts[:packet]) && opts[:output],
      do: Mix.raise("Supply --packet and a new --output path")

    {:ok, %{type: :regular, size: size}} = File.lstat(opts[:packet])
    if size > 2_097_152, do: Mix.raise("Packet exceeds 2 MiB")
    packet = opts[:packet] |> File.read!() |> Jason.decode!()

    case Scenario.replay(
           packet["profile"],
           packet["subject"],
           packet["arrivals"],
           packet["scenarios"]
         ) do
      {:ok, report} ->
        bytes =
          Jason.encode!(
            Map.put(
              report,
              :qualification,
              "Offline supplied packet; no runtime, quality, capacity or savings qualification"
            ),
            pretty: true
          )

        File.open!(opts[:output], [:write, :exclusive], fn io -> IO.binwrite(io, bytes) end)
        File.chmod!(opts[:output], 0o600)

        Mix.shell().info(
          "Wrote #{report.offered} offered arrivals across #{length(report.scenarios)} assumption-bound scenarios"
        )

      {:error, reason} ->
        Mix.raise("Scenario refused: #{reason}")
    end
  end
end
