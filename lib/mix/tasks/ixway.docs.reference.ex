defmodule Mix.Tasks.Ixway.Docs.Reference do
  @shortdoc "Generates the settings and environment-variable reference pages for ExDoc"

  @moduledoc """
  Writes the generated reference pages the ExDoc build publishes:

      mix ixway.docs.reference

  * `_build/docs-src/settings-reference.md`: the configuration guide's
    `settings-reference.md` followed by every declared setting, grouped
    (`Ixway.Docs.SettingsReference`).
  * `_build/docs-src/environment-variables.md`: `docs/site/environment-variables.md`
    followed by every environment variable that sets a setting.

  Rows show declared defaults for a standalone installation, never an
  installation's values. `mix docs` runs this first (see the `docs` alias), so
  the pages cannot drift from the settings catalogue.
  """

  use Mix.Task

  alias Ixway.Docs
  alias Ixway.Docs.SettingsReference
  alias IxwayWeb.SettingsReferenceText

  @output "_build/docs-src"

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.config")

    rows = SettingsReference.rows(Docs.catalog(), false)
    File.mkdir_p!(@output)

    write!(
      "settings-reference.md",
      SettingsReferenceText.markdown(File.read!("docs/configure/settings-reference.md"), rows)
    )

    write!(
      "environment-variables.md",
      SettingsReferenceText.environment_markdown(
        File.read!("docs/site/environment-variables.md"),
        rows
      )
    )
  end

  defp write!(name, content) do
    path = Path.join(@output, name)
    File.write!(path, content)
    Mix.shell().info("generated #{path}")
  end
end
