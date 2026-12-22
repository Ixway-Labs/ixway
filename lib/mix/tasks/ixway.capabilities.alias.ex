defmodule Mix.Tasks.Ixway.Capabilities.Alias do
  @shortdoc "Maps a benchmark publisher's model label to a model id ixway serves"

  @moduledoc """
  Records an `operator_mapped` alias and rebuilds the projection
  (ADR-0084 decision 3).

      mix ixway.capabilities.alias epoch_ai "claude-fable-5-1_high" claude-fable-5-1
      mix ixway.capabilities.alias epoch_ai "gpt-5.1-codex" gpt-5.1 --by operator

  This is the *only* way a fuzzy candidate starts routing. A `proposed_fuzzy`
  match — a date-suffix strip, say — is stored with its confidence and listed
  by the seed's summary, and is never consumed until it is promoted here,
  because a near-miss between a model and its `-codex` sibling routes coding
  traffic on the wrong model's score and looks like the router being bad
  rather than a string bug.

  An operator's mapping outranks every automatic method and a later seed
  never overwrites it.

  **Re-run the seed afterwards** when the label had resolved to nothing: an
  unresolved label produced an alias row and no score rows, so there is
  nothing yet for the mapping to reach. The next ingest of the same file
  writes them under the id you named, and is idempotent. A label that was
  already scored — one promoted from `proposed_fuzzy` — counts immediately,
  which is what the rebuild here is for.

  ## One Oban node, not two

  Switches Oban's queues off before booting, like every other capability task:
  a Mix task that boots the application otherwise starts the configured queues
  and grabs jobs it never meant to run.
  """

  use Mix.Task

  alias Ixway.Capabilities

  @requirements ["app.config"]

  @switches [by: :string]

  @impl Mix.Task
  def run(args) do
    {opts, rest, _invalid} = OptionParser.parse(args, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    case map(rest, opts[:by]) do
      {:ok, report} -> Mix.shell().info(text(report))
      {:error, reason} -> Mix.raise("capability alias failed: #{inspect(reason)}")
    end
  end

  @doc """
  Records the mapping and rebuilds. Public so the suite exercises the write
  and the rebuild rather than the printing.
  """
  @spec map(args :: [String.t()], resolved_by :: String.t() | nil) ::
          {:ok, map()} | {:error, term()}
  def map([source, label, model_ref], resolved_by) do
    Capabilities.alias(source, label, model_ref, resolved_by)
  end

  def map(_args, _resolved_by) do
    {:error, {:usage, "mix ixway.capabilities.alias SOURCE \"LABEL\" MODEL_REF [--by WHO]"}}
  end

  defp text(%{alias: mapped, ranked: ranked, projected: projected}) do
    """
    #{mapped.source}: "#{mapped.source_model_label}" -> #{mapped.model_ref} (operator_mapped)

    projection rebuilt: #{ranked} ranked row(s), #{projected} current row(s).

    If this label had no score rows, re-run the seed for #{mapped.source} so
    they land under the id you just named.
    """
  end
end
