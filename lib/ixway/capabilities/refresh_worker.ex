defmodule Ixway.Capabilities.RefreshWorker do
  @moduledoc """
  Tells every node to reload `capability_current` into its request-path ETS
  table (ADR-0084 decision 6).

  On the cron every fifteen minutes, and not because the table changes that
  often — it changes when an operator seeds a source, which is rarely. It is
  on the cron because **a dev-env `mix ixway.capabilities.seed` is a second
  Oban node**: it boots its own VM, writes Postgres, and exits, and the ETS
  table it filled dies with it. The serving nodes' copies are reached through
  the database or not at all, and a fifteen-minute ceiling on "I seeded a
  source and the router still cannot see it" is the difference between a
  working feature and a bug report.

  It broadcasts rather than warming. Oban's cron inserts one job for the whole
  cluster and one node runs it, while the table is per node; a job that
  warmed only its own node's copy left every other node on its boot snapshot
  until restart. Each node's `Ixway.Capabilities.Refresher` hears the signal,
  the running node's included, and reads the projection itself — the rows are
  never shipped over PubSub. The signal rides distributed Erlang, so it
  assumes the libcluster topology is connected, as Oban's own notifier does.

  A quarter-hour of staleness costs nothing: the strategy gates declared
  order, so an out-of-date table produces the ordering the operator declared,
  which is what it produces with no table at all.

  Queue `default` rather than `derive`: this is one broadcast, and it must not
  queue behind an hour of attribution work.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  alias Ixway.Capabilities

  @impl Oban.Worker
  def perform(%Oban.Job{}),
    do: Phoenix.PubSub.broadcast(Ixway.PubSub, Capabilities.topic(), {Capabilities, :refresh})
end
