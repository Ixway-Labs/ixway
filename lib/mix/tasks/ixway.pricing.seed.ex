defmodule Mix.Tasks.Ixway.Pricing.Seed do
  @shortdoc "Seeds the price table from the llm_db catalog"

  @moduledoc """
  Seeds `price_rows` from the llm_db catalog for every configured backend and
  refreshes the pricing snapshot. Catalog rows are backend-scoped, so a model
  id shared by two providers cannot inherit the wrong provider's price.

      $ mix ixway.pricing.seed
      $ mix ixway.pricing.seed --dry-run

  Re-runnable: unchanged rates are left alone; a changed rate closes the
  currently-effective catalog row and inserts a new one effective from now.
  Missing/unsupported rates close obsolete catalog rows for reviewed models.
  Missing cache tiers are never derived. Refused models and their reasons are
  printed. `--dry-run` previews inserts and closes without changing prices.
  Historical rates and operator declarations are preserved — see
  `Ixway.Pricing.Seeder`. On a running development server, invoke that module
  in-process: a second dev Mix VM can compile beneath the server and run jobs.
  """

  use Mix.Task

  @requirements ["app.start"]

  alias Ixway.Pricing.Seeder

  @impl Mix.Task
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: [dry_run: :boolean])
    if rest != [] or invalid != [], do: Mix.raise("Usage: mix ixway.pricing.seed [--dry-run]")

    case Seeder.run(Keyword.put(opts, :source, "task")) do
      {:ok, %{inserted: inserted, closed: closed, unchanged: unchanged, skipped: skipped}} ->
        Mix.shell().info(
          "pricing seed#{if opts[:dry_run], do: " (dry run)"}: #{inserted} inserted, #{closed} closed, #{unchanged} unchanged, #{length(skipped)} models refused"
        )

        for item <- skipped do
          Mix.shell().info("  #{item.backend || "unscoped"}/#{item.model}: #{item.reason}")
        end

      {:error, reason} ->
        Mix.raise("pricing seed failed: #{inspect(reason)}")
    end
  end
end
