Logger.configure(level: :warning)
Code.require_file("stream_settlement.exs", __DIR__)

# Run only inside the disposable database created by scripts/bench. The writer
# and the manually drained Oban jobs use separate, normally committing sessions.
repo = Application.fetch_env!(:ixway, Ixway.Repo)
database = System.fetch_env!("MIX_TEST_DATABASE_PREFIX")
true = Mix.env() == :test and repo[:database] == database
true = database =~ ~r/^ixway_local_bench_[0-9a-f]{32}$/
true = repo[:hostname] == "localhost" and is_nil(repo[:url])

repo =
  repo
  |> Keyword.put(:pool, DBConnection.ConnectionPool)
  |> Keyword.update!(:parameters, &Keyword.put(&1, :synchronous_commit, "on"))

Application.put_env(:ixway, Ixway.Repo, repo)
Application.put_env(:ixway, Ixway.Observe.UsageReceipts, enabled: true)
{:ok, _} = Application.ensure_all_started(:ixway)

%{rows: [[^database, "on"]]} =
  Ixway.Repo.query!("SELECT current_database(), current_setting('synchronous_commit')")

report = System.fetch_env!("LOCAL_BENCH_JOURNEYS")
Ixway.LocalBench.JourneySamples.database_facts(report <> ".committed")

ExUnit.start(autorun: false, seed: 1)

defmodule Ixway.LocalBench.CommittedStreamTest do
  use ExUnit.Case, async: false

  alias Ixway.LocalBench.JourneySamples
  alias Ixway.Observe.Blocks
  alias Ixway.Observe.Blocks.Sequence

  test "plan a previously unseen message sequence" do
    now = DateTime.utc_now()

    for count <- [16, 512] do
      body = %{
        "messages" => for(i <- 1..count, do: %{"role" => "user", "content" => "message #{i}"})
      }

      blocks = Blocks.walk(body)
      assert length(blocks) == count

      entry = %{
        request_id: Ecto.UUID.bingenerate(),
        key_id: Ecto.UUID.bingenerate(),
        blocks: blocks,
        requested_at: now
      }

      expected = Sequence.whole(entry.request_id, blocks, entry.key_id)
      assert expected.base_id == nil and expected.chain_to == [count]

      samples =
        for _ <- 0..12 do
          {ns, plan} = JourneySamples.timed(fn -> Sequence.plan([entry], now) end)
          assert plan == [expected]
          ns
        end

      JourneySamples.record(
        System.fetch_env!("LOCAL_BENCH_JOURNEYS"),
        "block sequence plan (#{count} messages, new root)",
        tl(samples),
        "#{count} distinct messages, no stored base"
      )
    end
  end

  test "commit and derive fresh and continuing streams" do
    Ixway.LocalBench.StreamSettlement.run(System.fetch_env!("LOCAL_BENCH_JOURNEYS"), :committed)
  end
end

stats = ExUnit.run()
File.write!(report <> ".status", Jason.encode!(Map.take(stats, [:total, :failures])))
if stats.failures > 0, do: System.halt(1)
