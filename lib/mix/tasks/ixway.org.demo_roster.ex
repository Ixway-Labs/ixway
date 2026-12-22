defmodule Mix.Tasks.Ixway.Org.DemoRoster do
  @shortdoc "Creates a demo org hierarchy and binds existing ledger identities to it (dev only)"

  @moduledoc """
  Fills a development database with a plausible org: four business units with
  two or three teams each, twenty-five people placed in them, personal-key
  agents placed with an owner, and identity claims for the account uuids and
  asserted users the ledger already holds, so by-unit views show real spend.

      mix ixway.org.demo_roster

  Refuses a production environment or a deployment configured as production.
  Idempotent: a second run changes nothing. Prints what it created.

  ## One Oban node, not two

  Like `mix ixway.outputs.backfill`, it switches Oban's queues off before
  booting, so it does not become a second node that grabs jobs.
  """

  use Mix.Task

  alias Ixway.Org.DemoRoster

  @impl Mix.Task
  def run(_argv) do
    if Mix.env() == :prod, do: Mix.raise("ixway.org.demo_roster is for development only")

    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    Mix.Task.run("app.start")

    case DemoRoster.run() do
      {:ok, summary} ->
        Mix.shell().info("""
        demo roster:
          units created:        #{summary.units}
          people created:       #{summary.people}
          memberships created:  #{summary.memberships}
          agents placed:        #{summary.agents_placed}
          identity claims made: #{summary.claims}
        """)

      {:error, :production} ->
        Mix.raise("ixway.org.demo_roster refuses to run against a production deployment")
    end
  end
end
