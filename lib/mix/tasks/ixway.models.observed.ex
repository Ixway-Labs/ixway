defmodule Mix.Tasks.Ixway.Models.Observed do
  @shortdoc "Lists models clients sent that no operator has declared a class for"

  @moduledoc """
  The reconciliation half of ADR-0083 decision 3.

      mix ixway.models.observed
      mix ixway.models.observed --json

  `observed_models` is a log of what clients actually sent and a `fail_open`
  key default actually served. `declared_capabilities` is what the operator
  wrote down. This prints the first against the second, so the set an
  operator still has to decide about is a list rather than an inference.

  A pair that has since been declared (or probed) still prints, marked
  `declared` — the log row is what was sent and that does not change, and
  seeing the reconciled ones is how an operator knows the outstanding list is
  shrinking rather than being pruned.

  Why it matters, in one line: under `routing.unknown_model = fail_open` an
  undeclared model costs the operator the routing they configured for it,
  because the key default declines to apply; under `known_only` it costs the
  client the request. Both are visible, neither is a silent downgrade —
  ADR-0083 decision 5.

  ## One Oban node, not two

  A Mix task that boots the application also boots Oban's queues — so a
  listing task grabs jobs it never meant to run and exits leaving them
  `executing` until `Lifeline` returns them. This task switches the queues off before starting the app: it
  reads and never writes.
  """

  use Mix.Task

  alias Ixway.Observe.ObservedModels

  @requirements ["app.config"]

  @switches [json: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    rows = rows()

    if opts[:json] do
      Mix.shell().info(Jason.encode!(rows))
    else
      Mix.shell().info(text(rows))
    end
  end

  @doc """
  Every observed pair with its declaration status, oldest first.

  Public so the suite exercises the query rather than the printing — the
  interesting part is the join against the live ETS descriptors, not the
  column widths.
  """
  @spec rows() :: [map()]
  def rows do
    Enum.map(ObservedModels.all(), fn observed ->
      %{
        backend: observed.backend_id,
        model: observed.model,
        first_seen_at: DateTime.to_iso8601(observed.first_seen_at),
        last_seen_at: DateTime.to_iso8601(observed.last_seen_at),
        requests: observed.request_count,
        declared: ObservedModels.declared?(observed.backend_id, observed.model)
      }
    end)
  end

  defp text([]) do
    """
    No observed models.

    Either nothing carries a `default_intent` — no key, principal or unit
    (ADR-0086) — or every model those clients send already has a declared
    capability class, which is the state ADR-0083 decision 5 asks for.
    """
  end

  defp text(rows) do
    undeclared = Enum.count(rows, &(not &1.declared))

    [
      "backend/model — first seen, last seen, requests\n\n",
      Enum.map(rows, &row_text/1),
      "\n#{length(rows)} observed pair(s), #{undeclared} still undeclared.\n",
      undeclared_hint(undeclared)
    ]
    |> IO.iodata_to_binary()
  end

  defp row_text(row) do
    marker = if row.declared, do: " [declared]", else: ""

    "  #{row.backend}/#{row.model}#{marker} — #{row.first_seen_at} to " <>
      "#{row.last_seen_at}, #{row.requests} request(s)\n"
  end

  defp undeclared_hint(0), do: ""

  defp undeclared_hint(_undeclared) do
    """

    Each undeclared pair is a model a key default declined to route, because
    ixway has no class for it (routing.unknown_model = fail_open). Add it to
    `declared_capabilities` with the class it belongs to, or set
    IXWAY_ROUTING_UNKNOWN_MODEL=known_only to refuse it instead.
    """
  end
end
