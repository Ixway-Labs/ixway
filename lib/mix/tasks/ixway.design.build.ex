defmodule Mix.Tasks.Ixway.Design.Build do
  @shortdoc "Generates telemetry.css and the daisyUI theme blocks from design/telemetry"

  @moduledoc """
  Regenerates the CSS the Telemetry design system owns, from `design/telemetry/`.

      mix ixway.design.build
      mix ixway.design.build --check

  Writes `assets/css/telemetry.css` and the region of `assets/css/app.css`
  between the `design:themes` marker comments. `--check` writes nothing and
  exits non-zero naming each file that differs from what the sources produce;
  `mix test` runs the same comparison (`Ixway.Design.BuildTest`).

  Run it after any change to `tokens.json`, `skin.css` or
  `components/bundle.css`. The sources and what each token family feeds are in
  `Ixway.Design.Build`.
  """

  use Mix.Task

  alias Ixway.Design.Build

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [check: :boolean])
    outputs = Build.generate()

    if opts[:check], do: check!(outputs), else: write!(outputs)
  end

  defp write!(outputs) do
    for {path, content} <- outputs do
      File.write!(path, content)
      Mix.shell().info("regenerated #{path}")
    end
  end

  defp check!(outputs) do
    case Enum.reject(outputs, fn {path, content} -> File.read(path) == {:ok, content} end) do
      [] ->
        Mix.shell().info("generated CSS matches design/telemetry")

      stale ->
        Mix.raise(
          "stale against design/telemetry: #{Enum.map_join(stale, ", ", &elem(&1, 0))} " <>
            "— run `mix ixway.design.build`"
        )
    end
  end
end
