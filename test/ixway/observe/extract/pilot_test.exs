defmodule Ixway.Observe.Extract.PilotTest do
  use ExUnit.Case, async: true
  alias Ixway.Observe.Extract.Pilot.{Corpus, Report, Review, Runner, Schema}
  alias Ixway.Routing.Intelligence.Config

  defp item(id, kind \\ "turn") do
    state = "## user\nfix login\n## final\nFixed the failing login test."

    %{
      "id" => id,
      "session_id" => id,
      "kind" => kind,
      "split" => "evaluation",
      "state" => state,
      "state_hash" => Config.fingerprint(state),
      "hard_products" => 0,
      "local_only" => false,
      "baseline" => %{"activity" => "fix", "domain" => "software", "outcome" => "partial"},
      "baseline_stale" => false
    }
  end

  defp corpus(items),
    do: %{
      "format" => "ixway.extraction-pilot-corpus.v1",
      "schema" => Schema.default(),
      "items" => items
    }

  defp answer(value),
    do: %{"choice" => value, "probabilities" => %{value => 1.0}, "confidence" => 1.0}

  test "human review withholds baseline predictions and safely embeds hostile source content" do
    source = item("one") |> Map.put("state", "</script><script>alert('source')</script>😀")
    c = corpus([source])
    payload = Review.payload(c, c["schema"], false)
    [row] = payload["items"]
    refute Map.has_key?(row, "baseline")
    refute Map.has_key?(row, "session_id")
    assert payload["review"]["labels"]["one"]["activity"] == nil
    assert payload["review"]["question_revision"] == Schema.fingerprint(c["schema"], false)
    html = Review.render(c, c["schema"], false)
    refute html =~ source["state"]
    assert html =~ "textContent=item.state"
    assert html =~ "connect-src 'none'"
    refute html =~ "localStorage"
    [_, encoded] = Regex.run(~r/id="payload">"([A-Za-z0-9+\/=]+)"<\/script>/, html)
    assert encoded |> Base.decode64!() |> Jason.decode!() == payload
  end

  test "schemas freeze the shipped vocabulary and reject unknown, renamed outcome and malformed additions" do
    schema = Schema.default()
    assert {:ok, ^schema} = Schema.validate(schema)

    custom =
      put_in(
        schema,
        ["activities", "summarize"],
        "Condense existing content while preserving its meaning"
      )

    assert {:ok, ^custom} = Schema.validate(custom)
    assert Schema.fingerprint(custom, false) != Schema.fingerprint(schema, false)

    assert {:error, :invalid_schema} =
             Schema.validate(put_in(schema, ["activities", "unknown"], "unsure"))

    assert {:error, :invalid_schema} =
             Schema.validate(put_in(schema, ["outcomes", "abandoned"], "stopped"))

    assert {:error, :invalid_schema} =
             Schema.validate(put_in(schema, ["domains", "bad-name"], "invalid"))
  end

  test "questions isolate closed axes and soft product presence from descriptions" do
    assert Map.keys(Schema.questions("turn", Schema.default())) |> Enum.sort() ==
             ~w(activity domain)

    questions = Schema.questions("session", Schema.default())
    assert Enum.sort(Map.keys(questions)) == ~w(activity archetype domain outcome)
    assert Jason.encode!(questions) =~ "__insufficient__"
    refute Jason.encode!(questions) =~ "\"unknown\""
    soft = Schema.questions("turn", Schema.default(), true)
    assert map_size(soft) == 7
    assert soft["product.answer"]["instructions"] =~ "presence only"
    refute Map.has_key?(soft, "product.commit")
  end

  test "session state withholds label shortcuts while retaining hard evidence and summary dependency" do
    data = %{
      turns: [
        %{
          labeled?: true,
          activity: "fix",
          domain: "software",
          summary: "Resolved login",
          keywords: ["hidden-keyword"]
        }
      ],
      shape: %{
        agents: 1,
        main: 1,
        subagents: 0,
        requests: 1,
        deepest: 1,
        tools: [],
        errors: 0,
        models: []
      },
      coverage: %{turns: 1, labeled: 1},
      opening: "Repair login",
      hard_products: 1,
      products: [
        %{kind: "code_change", source: "deterministic", title: "login.ex"},
        %{kind: "decision", source: "llm", title: "hidden-soft-label"}
      ]
    }

    state = Corpus.session_state(data)
    assert state =~ "Resolved login"
    assert state =~ "code_change x1 deterministic"
    refute state =~ "fix/software"
    refute state =~ "hidden-keyword"
    refute state =~ "hidden-soft-label"
  end

  test "repeated content transitively joins sessions into the same partition" do
    items = [
      %{"session_id" => "a", "state_hash" => "x"},
      %{"session_id" => "b", "state_hash" => "y"},
      %{"session_id" => "b", "state_hash" => "x"},
      %{"session_id" => "c", "state_hash" => "y"}
    ]

    partitions = Corpus.partition(items)
    assert partitions |> Enum.map(& &1["split"]) |> Enum.uniq() |> length() == 1
    assert Corpus.partition(Enum.reverse(items)) |> Enum.reverse() == partitions
  end

  test "agreement is not accuracy; failed reviewed items stay in quality and coverage denominators" do
    items = [item("a"), item("b"), item("c")]

    results = [
      %{
        "id" => "a",
        "status" => "ok",
        "answers" => %{"activity" => answer("fix")},
        "latency_ms" => 10,
        "cost_usd" => 0.001
      },
      %{
        "id" => "b",
        "status" => "ok",
        "answers" => %{"activity" => answer(Schema.abstain())},
        "latency_ms" => 20,
        "cost_usd" => nil
      },
      %{"id" => "c", "status" => "error", "latency_ms" => 100, "cost_usd" => nil}
    ]

    report = Report.run(corpus(items), results)
    assert report["cohorts"]["turn.evaluation.activity"]["accuracy_all_reviewed"] == nil
    labels = %{"labels" => Map.new(items, &{&1["id"], %{"activity" => "fix"}})}
    scored = Report.run(corpus(items), results, labels)
    metrics = scored["cohorts"]["turn.evaluation.activity"]
    assert metrics["accuracy_all_reviewed"] == 1 / 3
    assert List.last(metrics["thresholds"])["coverage"] == 1 / 3
    assert metrics["macro_f1"] == 0.5
    assert scored["unpriced_attempts"] == 2
    assert scored["latency_ms"] == %{"p50" => 20, "p95" => 100}
  end

  test "independent labels bind both corpus and question revision" do
    c = corpus([item("a")])
    labels = Report.review_template(c, Schema.default(), false) |> Map.put("reviewer", "operator")
    assert :ok = Report.validate_labels(labels, c, Schema.default(), false)

    assert {:error, :invalid_independent_labels} =
             Report.validate_labels(
               Map.put(labels, "corpus_hash", "wrong"),
               c,
               Schema.default(),
               false
             )

    assert {:error, :invalid_independent_labels} =
             Report.validate_labels(
               put_in(labels, ["labels", "a", "activity"], "invented"),
               c,
               Schema.default(),
               false
             )

    assert {:error, :invalid_independent_labels} =
             Report.validate_labels(
               Map.put(labels, "source", "incumbent"),
               c,
               Schema.default(),
               false
             )
  end

  test "raw delivered remains visible while effective outcome respects the detector gate" do
    session = item("s", "session")
    a = answer("delivered")
    assert Schema.effective(a, session) == "partial"
    assert a["choice"] == "delivered"
    assert Schema.effective(a, Map.put(session, "hard_products", 1)) == "delivered"
  end

  test "runner journals before inference, retains unknown reservations and never resumes a directory" do
    out = Path.join(System.tmp_dir!(), "ixway-pilot-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(out) end)

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "http://localhost:8008",
        "model" => "kev-pinned",
        "residency" => "local",
        "credential" => nil,
        "calls_per_minute" => 10_000
      })

    evaluator = fn _profile, _state, _questions ->
      assert File.read!(Path.join(out, "attempts.jsonl")) =~ "\"event\":\"intent\""
      {:error, :connection}
    end

    c = corpus([item("a"), item("b"), item("c")])
    result = Runner.evaluate(c, profile, out, max_usd: 0.02, evaluator: evaluator)
    assert result["stopped"] == "budget_reservation"
    assert length(result["results"]) == 2
    assert result["accounted_usd"] == 0.02
    assert File.stat!(Path.join(out, "results.json")).mode |> Bitwise.band(0o777) == 0o600
    assert_raise File.Error, fn -> Runner.evaluate(c, profile, out, evaluator: evaluator) end
  end

  test "cloud evaluations refuse local-only or unrecorded residency before creating a run" do
    out =
      Path.join(System.tmp_dir!(), "ixway-pilot-residency-#{System.unique_integer([:positive])}")

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "https://example.org",
        "model" => "pinned",
        "residency" => "cloud",
        "credential" => nil
      })

    for restricted <- [
          Map.put(item("a"), "local_only", true),
          Map.delete(item("a"), "local_only")
        ] do
      assert_raise MatchError, fn -> Runner.evaluate(corpus([restricted]), profile, out) end
      refute File.exists?(out)
    end
  end

  test "a timed-out attempt cannot deliver a late success or poison the following attempt" do
    out =
      Path.join(System.tmp_dir!(), "ixway-pilot-deadline-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(out) end)

    {:ok, profile} =
      Config.profile(%{
        "provider" => "endpoint",
        "base_url" => "http://localhost:8008",
        "model" => "kev-pinned",
        "residency" => "local",
        "credential" => nil,
        "timeout_ms" => 100,
        "calls_per_minute" => 10_000
      })

    slow =
      item("slow")
      |> Map.put("state", "slow")
      |> Map.put("state_hash", Config.fingerprint("slow"))

    fast =
      item("fast")
      |> Map.put("state", "fast")
      |> Map.put("state_hash", Config.fingerprint("fast"))

    response = %{
      "model" => "kev-pinned",
      "answers" => %{"activity" => answer("fix"), "domain" => answer("software")},
      "usage" => %{"input_tokens" => 10, "output_tokens" => 0}
    }

    evaluator = fn _profile, state, _questions ->
      if state == "slow" do
        # A timed-out socket can leave a transport message in its caller's mailbox.
        send(self(), {:tcp_closed, :old_socket})
        Process.sleep(200)
        {:ok, response}
      else
        receive do
          {:tcp_closed, :old_socket} -> {:error, :stale_socket}
        after
          0 -> {:ok, response}
        end
      end
    end

    result = Runner.evaluate(corpus([slow, fast]), profile, out, evaluator: evaluator)
    assert [timed_out, completed] = result["results"]
    assert timed_out["status"] == "error"
    assert timed_out["error"] == "timeout"
    assert timed_out["cost_usd"] == nil
    assert completed["status"] == "ok"
    assert result["accounted_usd"] == 0.02
  end
end
