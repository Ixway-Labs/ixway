defmodule Mix.Tasks.Ixway.Extract.PilotTest do
  # The command configures the application-wide logger.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ixway.Observe.Extract.Pilot.Schema
  alias Ixway.Routing.Intelligence.Config
  alias Mix.Tasks.Ixway.Extract.Pilot

  setup do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "exports require an explicit, bounded and unambiguous cohort before database access" do
    key = Ecto.UUID.generate()

    for {args, reason} <- [
          {[], ~r/Choose export/},
          {~w(export --invalid), ~r/Unknown pilot/},
          {["export"], ~r/Choose --all-keys/},
          {["export", "--all-keys", "--key-id", key], ~r/Choose --all-keys/},
          {~w(export --key-id invalid), ~r/Invalid key UUID/},
          {~w(export --all-keys --sessions 0 --turns 0), ~r/Invalid cohort/},
          {~w(export --all-keys --pool 10001), ~r/Invalid cohort/},
          {["export", "--key-id", key], ~r/Missing --out/},
          {~w(review --corpus missing.json), ~r/JSON input unavailable/}
        ] do
      assert_raise Mix.Error, reason, fn -> Pilot.run(args) end
    end
  end

  @tag :tmp_dir
  test "an unaffordable first call produces a zero-attempt report tied to its exact corpus", %{
    tmp_dir: dir
  } do
    corpus = Path.join(dir, "input.json")
    profile = Path.join(dir, "profile.json")
    out = Path.join(dir, "run")
    review = Path.join(dir, "review")
    report = Path.join(dir, "scored.json")
    source = corpus("review only")
    File.write!(corpus, Jason.encode!(source))

    File.write!(
      profile,
      Jason.encode!(%{
        "provider" => "endpoint",
        "base_url" => "http://127.0.0.1:1",
        "model" => "pinned-test",
        "residency" => "local",
        "reservation_usd" => "0.01",
        "credential" => nil
      })
    )

    capture_io(fn -> Pilot.run(["review", "--corpus", corpus, "--out", review]) end)
    assert File.read!(Path.join(review, "review.html")) =~ "connect-src 'none'"

    result =
      capture_io(fn ->
        Pilot.run([
          "run",
          "--corpus",
          corpus,
          "--profile",
          profile,
          "--out",
          out,
          "--max-usd",
          "0.001"
        ])
      end)

    assert %{"stopped" => "budget_reservation", "accounted_usd" => dollars} =
             Jason.decode!(result)

    assert dollars == 0
    refute File.exists?(Path.join(out, "attempts.jsonl"))

    score = ["report", "--corpus", corpus, "--results", Path.join(out, "results.json")]
    output = capture_io(fn -> Pilot.run(score ++ ["--out", report]) end)
    assert %{"items" => 1, "attempted" => 0, "succeeded" => 0} = Jason.decode!(output)
    assert Jason.decode!(output) == Jason.decode!(File.read!(report))
    File.write!(corpus, Jason.encode!(corpus("changed after review")))
    assert_raise Mix.Error, ~r/revision mismatch/, fn -> Pilot.run(score) end
  end

  defp corpus(state) do
    %{
      "format" => "ixway.extraction-pilot-corpus.v1",
      "schema" => Schema.default(),
      "items" => [
        %{
          "id" => "one",
          "session_id" => "sample",
          "kind" => "turn",
          "split" => "evaluation",
          "state" => state,
          "state_hash" => Config.fingerprint(state),
          "hard_products" => 0,
          "local_only" => true,
          "baseline" => %{"activity" => "fix", "domain" => "software"},
          "baseline_stale" => false
        }
      ]
    }
  end
end
