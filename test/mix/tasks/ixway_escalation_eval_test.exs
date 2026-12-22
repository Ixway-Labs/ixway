defmodule Mix.Tasks.Ixway.Escalation.EvalTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Intent, Registry}
  alias Ixway.Gateway.Routing.Classifier.Document
  alias Ixway.Gateway.Routing.{Declared, Escalation}
  alias Ixway.Observe.{RawCapture, RequestRecord}
  alias Ixway.Observe.Routing.Escalation.Judgment
  alias Mix.Tasks.Ixway.Escalation.Eval, as: Task

  defmodule Client do
    def validate_config, do: :ok

    def judge(_answer, _opts) do
      send(Application.fetch_env!(:ixway, :escalation_eval_test_pid), :judge_called)
      {:ok, %{verdict: "adequate", request_id: nil}}
    end
  end

  setup do
    snapshot = Registry.snapshot()
    shell = Mix.shell()
    oban = Application.get_env(:ixway, Oban)
    Application.put_env(:ixway, :escalation_eval_test_pid, self())
    Mix.shell(Mix.Shell.Process)

    as = "ixway/escalation-eval-#{System.unique_integer([:positive])}"

    opts = [
      model: "judge",
      prompt_file: "priv/routing/escalation/prompt.md",
      call: :deferred,
      client: Client
    ]

    {:ok, _document} = Document.load(opts[:prompt_file])

    put_intent(%Intent{
      name: as,
      capability: :standard,
      targets: [%{backend: "test", model: "efficient"}],
      strategy: {Escalation, opts},
      mode: :shadow,
      pin: false
    })

    on_exit(fn ->
      Registry.restore(snapshot)
      Mix.shell(shell)

      if oban,
        do: Application.put_env(:ixway, Oban, oban),
        else: Application.delete_env(:ixway, Oban)

      Application.delete_env(:ixway, :escalation_eval_test_pid)
    end)

    %{as: as, opts: opts}
  end

  test "report-only emits JSON without asking the judge and disables Oban work", ctx do
    request = insert_request("historical", DateTime.utc_now())
    generation = Escalation.revision(Registry.intent(ctx.as) |> elem(1), ctx.opts)
    insert_judgment(request, ctx.as, generation)

    result = run_task(["--as", ctx.as, "--generation", generation])

    assert result["sampled"] == 1
    assert result["generations"] == [generation]
    refute_received :judge_called
    assert Application.fetch_env!(:ixway, Oban)[:queues] == false
    assert Application.fetch_env!(:ixway, Oban)[:plugins] == false
  end

  test "forecast uses a bounded recent window and reports generation, since, and labels", ctx do
    now = DateTime.utc_now()
    old = insert_request("historical-only", DateTime.add(now, -10, :second))
    newest = insert_request("historical-only", now)
    generation = Escalation.revision(Registry.intent(ctx.as) |> elem(1), ctx.opts)
    labels = labels_file(%{newest.id => "adequate"})

    result =
      run_task([
        "--forecast",
        "--intent",
        "historical-only",
        "--as",
        ctx.as,
        "--generation",
        generation,
        "--since",
        DateTime.add(now, -1, :hour) |> DateTime.to_iso8601(),
        "--labels",
        labels,
        "--limit",
        "1"
      ])

    assert_receive :judge_called
    refute_received :judge_called
    assert [%Judgment{request_id: id, generation: ^generation}] = Repo.all(Judgment)
    assert id == newest.id
    refute id == old.id
    assert result["sampled"] == 1
    assert result["quality"]["agreed"] == 1
  end

  test "generation and since filter existing report rows", ctx do
    now = DateTime.utc_now()
    included = insert_request("report-filter", now)
    wrong_generation = insert_request("report-filter", DateTime.add(now, -1, :second))
    too_old = insert_request("report-filter", DateTime.add(now, -2, :second))
    insert_judgment(included, ctx.as, "selected", inserted_at: now)
    insert_judgment(wrong_generation, ctx.as, "other", inserted_at: now)
    insert_judgment(too_old, ctx.as, "selected", inserted_at: DateTime.add(now, -2, :hour))

    result =
      run_task([
        "--as",
        ctx.as,
        "--generation",
        "selected",
        "--since",
        DateTime.add(now, -1, :hour) |> DateTime.to_iso8601()
      ])

    assert result["sampled"] == 1
    assert result["generations"] == ["selected"]
    refute_received :judge_called
  end

  test "argument validation is friendly and happens before application work" do
    for {args, message} <- [
          {[], ~r/use --as/},
          {["--as", ""], ~r/use --as/},
          {["--as", "x", "--forecast"], ~r/--forecast requires --intent/},
          {["--as", "x", "--forecast", "--intent", ""], ~r/--forecast requires --intent/},
          {["--as", "x", "--limit", "0"], ~r/limit must be in 1..1000/},
          {["--as", "x", "--limit", "1001"], ~r/limit must be in 1..1000/},
          {["--as", "x", "--since", "yesterday"], ~r/ISO8601 UTC/},
          {["--as", "x", "extra"], ~r/unexpected or unsupported/}
        ] do
      assert_raise Mix.Error, message, fn -> Task.run(args) end
    end
  end

  test "live is report-only and exact cohorts cannot be silently truncated", ctx do
    request = insert_request("bounded-live", DateTime.utc_now())
    insert_judgment(request, ctx.as, "live-gen", source: "live")
    path = labels_file([request.id])
    result = run_task(["--as", ctx.as, "--source", "live", "--request-ids", path])
    assert result["source"] == "live"
    assert result["sampled"] == 1
    assert result["coverage"]["requested_cohort"] == 1
    refute_received :judge_called

    assert_raise Mix.Error, ~r/live.*report-only/, fn ->
      Task.run(["--as", ctx.as, "--intent", "bounded-live", "--forecast", "--source", "live"])
    end

    assert_raise Mix.Error, ~r/source/, fn -> Task.run(["--as", ctx.as, "--source", "other"]) end

    assert_raise Mix.Error, ~r/bounds/, fn ->
      Task.run([
        "--as",
        ctx.as,
        "--since",
        "2026-09-10T00:00:00Z",
        "--until",
        "2026-09-09T00:00:00Z"
      ])
    end
  end

  test "an explicit stale generation is refused before any forecast call", ctx do
    insert_request("frozen-forecast", DateTime.utc_now())

    assert_raise Mix.Error, ~r/generation/, fn ->
      Task.run([
        "--as",
        ctx.as,
        "--intent",
        "frozen-forecast",
        "--forecast",
        "--generation",
        "stale"
      ])
    end

    refute_received :judge_called
    assert Repo.all(Judgment) == []
  end

  test "invalid labels are rejected before forecast spending", ctx do
    insert_request("label-validation", DateTime.utc_now())
    labels = labels_file(%{Ecto.UUID.generate() => "not-a-verdict"})

    assert_raise Mix.Error, ~r/invalid independent labels/, fn ->
      Task.run([
        "--forecast",
        "--intent",
        "label-validation",
        "--as",
        ctx.as,
        "--labels",
        labels
      ])
    end

    assert Repo.all(Judgment) == []
    refute_received :judge_called
  end

  test "labels reject unreadable, malformed, non-object, and invalid-id inputs before boot" do
    malformed = labels_file("{")
    non_object = labels_file(["adequate"])
    invalid_id = labels_file(%{"not-a-uuid" => "adequate"})

    assert_raise Mix.Error, ~r/could not read labels/, fn ->
      Task.run(["--as", "unused", "--labels", malformed <> ".missing"])
    end

    assert_raise Mix.Error, ~r/valid JSON/, fn ->
      Task.run(["--as", "unused", "--labels", malformed])
    end

    assert_raise Mix.Error, ~r/JSON object/, fn ->
      Task.run(["--as", "unused", "--labels", non_object])
    end

    assert_raise Mix.Error, ~r/invalid independent labels/, fn ->
      Task.run(["--as", "unused", "--labels", invalid_id])
    end
  end

  test "unknown and non-escalation --as intents raise Mix errors" do
    assert_raise Mix.Error, ~r/unknown intent/, fn -> Task.run(["--as", "ixway/missing"]) end

    name = "ixway/declared-eval"

    put_intent(%Intent{
      name: name,
      capability: :standard,
      targets: [%{backend: "test", model: "efficient"}],
      strategy: {Declared, []},
      mode: :shadow,
      pin: true
    })

    assert_raise Mix.Error, ~r/using answer-aware escalation/, fn ->
      Task.run(["--as", name])
    end
  end

  test "versioned labels reject ownership, generation and duplicate defects before spending",
       ctx do
    request = insert_request("versioned-preflight", DateTime.utc_now())
    generation = Escalation.revision(Registry.intent(ctx.as) |> elem(1), ctx.opts)
    entry = label_entry(request)

    for {document, message} <- [
          {label_document(generation, [Map.put(entry, "session_id", "forged")]), ~r/ownership/},
          {label_document("old-generation", [entry]), ~r/generation mismatch/},
          {label_document(generation, [entry, entry]), ~r/duplicate/}
        ] do
      path = labels_file(document)

      assert_raise Mix.Error, message, fn ->
        Task.run([
          "--as",
          ctx.as,
          "--forecast",
          "--intent",
          "versioned-preflight",
          "--labels",
          path
        ])
      end

      assert Repo.all(Judgment) == []
      refute_received :judge_called
    end
  end

  test "historical generation labels remain usable without matching current policy", ctx do
    request = insert_request("historical-labels", DateTime.utc_now())
    insert_judgment(request, ctx.as, "old-generation")
    path = labels_file(label_document("old-generation", [label_entry(request)]))
    result = run_task(["--as", ctx.as, "--generation", "old-generation", "--labels", path])
    assert result["quality"]["held_out"]["evaluated_labeled"] == 1
    assert result["quality"]["held_out"]["sessions"]["evaluated"] == 1
    refute_received :judge_called
  end

  test "duplicate legacy JSON keys fail before intent lookup" do
    id = Ecto.UUID.generate()
    path = labels_file(~s({"#{id}":"adequate","#{id}":"unknown"}))

    assert_raise Mix.Error, ~r/duplicate/, fn ->
      Task.run(["--as", "unused", "--labels", path])
    end
  end

  defp label_entry(request) do
    %{
      "request_id" => request.id,
      "session_id" => request.session_id,
      "virtual_key_id" => request.virtual_key_id,
      "verdict" => "adequate",
      "split" => "held_out",
      "adjudication" => "confirmed",
      "provenance" => %{
        "reviewer" => "independent-reviewer",
        "evidence_ref" => "fixture:reviewed",
        "independent" => true
      }
    }
  end

  defp label_document(generation, entries),
    do: %{
      "schema_version" => 1,
      "rubric_version" => "answer-quality@1",
      "policy_generation" => generation,
      "labels" => entries
    }

  defp run_task(args) do
    Task.run(args)

    receive do
      {:mix_shell, :info, [output]} -> Jason.decode!(output)
    after
      100 -> flunk("task emitted no JSON")
    end
  end

  defp put_intent(intent), do: :ok = Registry.put_intent(intent)

  defp insert_request(recorded_intent, requested_at) do
    id = Ecto.UUID.generate()

    request =
      Repo.insert!(%RequestRecord{
        id: id,
        session_id: Ecto.UUID.generate(),
        session_source: "client_header",
        status: "ok",
        http_status: 200,
        ingress_dialect: "anthropic",
        stream: false,
        requested_at: requested_at,
        completed_at: requested_at,
        inserted_at: requested_at,
        resolved_model: "efficient",
        backend_id: "test",
        unpriced: true,
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: id,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, id),
        routing_decision: %{
          "intent" => recorded_intent,
          "candidate_states" => [
            %{"backend" => "test", "model" => "efficient", "capability_class" => "standard"}
          ]
        }
      })

    Repo.insert!(%RawCapture{
      gateway_request_id: id,
      method: "POST",
      path: "/v1/messages",
      inserted_at: requested_at,
      request_body:
        Jason.encode!(%{"messages" => [%{"role" => "user", "content" => "Answer this."}]}),
      response_body:
        Jason.encode!(%{
          "role" => "assistant",
          "stop_reason" => "end_turn",
          "content" => [%{"type" => "text", "text" => "The answer."}]
        })
    })

    request
  end

  defp insert_judgment(request, intent, generation, opts \\ []) do
    inserted_at = Keyword.get(opts, :inserted_at, DateTime.utc_now())

    Repo.insert!(%Judgment{
      request_id: request.id,
      session_id: request.session_id,
      intent: intent,
      generation: generation,
      source: Keyword.get(opts, :source, "offline"),
      verdict: "adequate",
      latency_ms: 10,
      judged_at: inserted_at,
      inserted_at: inserted_at,
      updated_at: inserted_at
    })
  end

  defp labels_file(labels) do
    path =
      Path.join(System.tmp_dir!(), "escalation-labels-#{System.unique_integer([:positive])}.json")

    contents = if is_binary(labels), do: labels, else: Jason.encode!(labels)
    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end
end
