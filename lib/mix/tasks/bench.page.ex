defmodule Mix.Tasks.Bench.Page do
  @shortdoc "Regenerates docs/performance.md from the committed bench report"

  @moduledoc """
  Renders `docs/performance.md` from the published snapshot
  (`docs/performance.json`) without running the bench.

      mix bench.page
      mix bench.page --check

  `--check` regenerates into memory and exits non-zero if the committed page
  differs — the published numbers and the committed run must not be allowed
  to drift apart silently, and an empty diff is the only proof of that
  anyone can check quickly.

  `mix bench.overhead --page` calls the same renderer against a fresh run.
  """

  use Mix.Task

  alias Ixway.Bench.Page

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [check: :boolean])

    report =
      case File.exists?(Page.report_path()) do
        true ->
          Page.read_report!()

        false ->
          Mix.raise(
            "no #{Page.report_path()} — publish a run first with " <>
              "`mix bench.overhead --page`"
          )
      end

    rendered = report |> Page.render() |> IO.iodata_to_binary()

    if opts[:check], do: check!(rendered), else: write!(rendered)
  end

  defp write!(rendered) do
    File.write!(Page.page_path(), rendered)
    Mix.shell().info("regenerated #{Page.page_path()} from #{Page.report_path()}")
  end

  defp check!(rendered) do
    case File.read(Page.page_path()) do
      {:ok, ^rendered} ->
        Mix.shell().info("#{Page.page_path()} matches #{Page.report_path()}")

      {:ok, _stale} ->
        Mix.raise(
          "#{Page.page_path()} is stale against #{Page.report_path()} — run `mix bench.page`"
        )

      {:error, reason} ->
        Mix.raise("cannot read #{Page.page_path()}: #{:file.format_error(reason)}")
    end
  end
end
