defmodule Mix.Tasks.Bench.SystemOne do
  @moduledoc """
  Measures the System One strategy's bounded ranking path.

      MIX_ENV=test mix bench.system_one --check
      MIX_ENV=test mix bench.system_one --check --regression

  The deliberate 20ms stall must fail the 10ms p95 safety ceiling. Run only in
  an isolated test VM: this instrument resets the strategy evidence cache.
  It makes no provider calls. Whole-gateway overhead remains bench.overhead.
  """
  alias Ixway.Bench.SystemOne
  use Mix.Task
  @shortdoc "Measure System One ranking with a watched regression gate"
  @impl true
  def run(args) do
    unless Mix.env() == :test, do: Mix.raise("Run in MIX_ENV=test in an isolated checkout")

    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [check: :boolean, regression: :boolean])

    unless rest == [] and invalid == [], do: Mix.raise("Use --check and optional --regression")
    Mix.Task.run("app.start")
    report = SystemOne.run(regression: opts[:regression])
    Mix.shell().info(Jason.encode!(report, pretty: true))

    if opts[:check] == true and not report.gate.passed,
      do: Mix.raise("System One ranking exceeded its p95 safety ceiling")
  end
end
