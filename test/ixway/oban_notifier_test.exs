defmodule Ixway.ObanNotifierTest do
  use ExUnit.Case, async: true

  # ADR-0024: Oban's notification pub/sub rides distributed Erlang, not
  # Postgres LISTEN/NOTIFY. The database must need nothing beyond plain SQL
  # semantics for background jobs to work.

  test "the app's Oban instance is configured with the PG notifier" do
    assert Application.get_env(:ixway, Oban)[:notifier] == Oban.Notifiers.PG
  end

  test "the PG notifier delivers a listen/notify roundtrip off-database" do
    name = __MODULE__.Oban

    start_supervised!(
      {Oban,
       name: name,
       repo: Ixway.Repo,
       notifier: Oban.Notifiers.PG,
       queues: [],
       plugins: false,
       peer: false}
    )

    :ok = Oban.Notifier.listen(name, [:adr_0024_probe])
    :ok = Oban.Notifier.notify(name, :adr_0024_probe, %{"ping" => "pong"})

    assert_receive {:notification, :adr_0024_probe, %{"ping" => "pong"}}
  end
end
