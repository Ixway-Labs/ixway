if Mix.env() != :test, do: Mix.raise("Run mix test.plumbline in MIX_ENV=test.")

Code.require_file("plumbline_gate.exs", __DIR__)

report = Ixway.PlumblineGate.measure(System.argv())
Ixway.PlumblineGate.verify!(report)

Mix.shell().info(
  "Plumbline gateway measured and protected through Type checked " <>
    "(#{report.coverage}% coverage, #{report.floor}% floor)."
)
