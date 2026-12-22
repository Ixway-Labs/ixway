defmodule Ixway.Ask.SingleQueryTest do
  @moduledoc """
  The ladder's last rung (ADR-0069 §3.4) against the scripted
  stub: one validated query spec, run and rendered by ixway, with the
  model's prose never becoming the answer; one repair turn and no more;
  and `auto`'s fall-through from a loop that would have settled
  `ungrounded`.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Ask.{Loop, Prompt, SingleQuery}
  alias Ixway.AskQuestions
  alias Ixway.AskStubBackend
  alias Ixway.Gateway.Key
  alias Ixway.Pricing.Table
  alias Ixway.Query.Presenter.Result
  alias Ixway.Query.{Scope, Spec}
  alias Lemieux.Providers.Scripted

  @model "ask-stub-model"
  # The object a cooperating model replies with, fenced the way one does.
  @valid_reply ~s(```json\n{"from": "projects", "aggregate": [{"count": true}]}\n```)
  @unknown_entity ~s({"from": "nowhere", "aggregate": [{"count": true}]})
  @emulated ~s({"name": "run_query", "arguments": {"from": "requests"}}\nSpend was $150.)

  setup do
    # $1000 per million input tokens: the stub's 100-token turn costs $0.10.
    {:ok, _count} =
      Table.put_rows([
        %{
          pattern: @model,
          usage_type: "input",
          usd_per_million: Decimal.new("1000"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        },
        %{
          pattern: @model,
          usage_type: "output",
          usd_per_million: Decimal.new("0"),
          effective_from: ~U[2026-01-01 00:00:00Z],
          provenance: "catalog"
        }
      ])

    :ok
  end

  defp run(script, opts) do
    parent = self()
    {limits, opts} = Keyword.pop(opts, :limits, %{})
    {mode, opts} = Keyword.pop(opts, :mode)

    config = %{
      model: @model,
      backend_id: "ask-stub",
      remote?: false,
      key: %Key{name: "ask", role: "ask"},
      mode: mode,
      limits:
        Map.merge(
          %{max_cost_usd: 0.25, max_tool_calls: 8, max_iterations: 12, result_row_cap: 200},
          limits
        )
    }

    provider = AskStubBackend.provider(script)

    outcome =
      Loop.run(
        Keyword.get(opts, :question, "How many projects?"),
        Keyword.merge(
          [
            scope: Scope.universal(),
            config: config,
            provider: provider,
            emit: &send(parent, {:ask_event, &1})
          ],
          opts
        )
      )

    Enum.each(Scripted.requests(provider), &send(parent, {:ask_stub_request, &1}))
    outcome
  end

  defp events do
    Stream.repeatedly(fn ->
      receive do
        {:ask_event, event} -> event
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  ## The reply, read as a spec

  test "a fenced object parses; prose without one, and a refused grammar, come back as problems" do
    assert {:ok, %{"from" => "projects"}, %Spec{from: :projects}} =
             SingleQuery.parse_reply(@valid_reply)

    assert {:invalid, [problem], nil} = SingleQuery.parse_reply("I would need to query requests.")
    assert problem.message =~ "no JSON object"

    assert {:invalid, problems, %{"from" => "nowhere"}} =
             SingleQuery.parse_reply(@unknown_entity)

    assert SingleQuery.problems_text(problems) =~ "from"
  end

  test "ixway's headline states the query, not the model's reading of it" do
    result = %Result{
      result_id: "r1",
      entity: :requests,
      shape: :table,
      spec: nil,
      columns: [],
      rows: [],
      row_count: 12,
      elapsed_ms: 8,
      truncated: false,
      more: false,
      notes: []
    }

    spec = %{
      "from" => "requests",
      "group_by" => ["model", %{"time" => "day"}],
      "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
      "time_range" => %{"last" => "7d"}
    }

    answer = SingleQuery.answer(spec, result)

    assert answer =~ "12 rows from requests"
    assert answer =~ "grouped by model and day"
    assert answer =~ "measuring spend"
    assert answer =~ "over the last 7d"
    assert answer =~ "(8 ms)"

    assert SingleQuery.answer(spec, %{result | row_count: 1, truncated: true}) =~ "1 row from"
    assert SingleQuery.answer(spec, %{result | truncated: true}) =~ "truncated"
  end

  test "the worked examples in the prompt are queries this gateway actually accepts" do
    for {question, query} <- Prompt.example_queries() do
      assert {:ok, %Spec{}} = Spec.parse(query), "example broke: #{question}"
    end

    prompt = Prompt.single_query()
    assert prompt =~ "exactly one JSON object and nothing else"
    assert prompt =~ "## Entities"
    assert prompt =~ "### requests"
    # The schema is inlined because no tool is sent to fetch it.
    refute prompt =~ "describe_schema"
  end

  ## single_query mode

  test "reasoning can produce a validated query within the output allowance" do
    outcome =
      run(
        [
          fn request ->
            if request.params[:max_tokens] < 8_192,
              do: {:stop, "max_tokens", []},
              else: {:text, [@valid_reply]}
          end
        ],
        mode: :single_query
      )

    assert outcome.outcome == "answered"
    assert outcome.iterations == 1
    assert [%{name: "single_query", ok: true, result_id: id}] = outcome.tool_calls
    assert Map.has_key?(outcome.results, id)
    assert_receive {:ask_stub_request, request}
    assert request.params[:max_tokens] == 8_192
    assert request.tools == []
    refute_receive {:ask_stub_request, _request}
  end

  test "a valid spec on the first try is answered by ixway, with the model writing no prose" do
    outcome =
      run([{:text, ["Here you go:\n", @valid_reply]}], mode: :single_query)

    assert outcome.outcome == "answered"
    assert outcome.stop_reason == "single_query"
    assert outcome.mode == "single_query"
    assert outcome.iterations == 1

    assert outcome.answer =~ "Answered by one query"
    assert outcome.answer =~ "from projects"
    refute outcome.answer =~ "Here you go"
    refute outcome.answer =~ "```"

    assert [%{name: "single_query", ok: true, result_id: result_id, spec: spec}] =
             outcome.tool_calls

    assert spec["from"] == "projects"
    assert %{^result_id => %Result{}} = outcome.results

    # Nothing the model said is streamed to the page in this phase.
    events = events()
    refute Enum.any?(events, &match?({:text_delta, _}, &1))
    assert Enum.any?(events, &match?({:tool_call, %{index: 1, name: "single_query"}}, &1))
    assert Enum.any?(events, &match?({:tool_result, %{index: 1, ok: true}}, &1))
    assert List.last(events) == {:stopped, :answered}
  end

  test "the single-query turn sends no tools, no tool_choice, and the single-query prompt" do
    run([{:text, [@valid_reply]}], mode: :single_query)

    assert_receive {:ask_stub_request, request}
    assert request.tools == []
    refute Keyword.has_key?(request.params, :tool_choice)
    assert request.system =~ "exactly one JSON object and nothing else"
    refute request.system =~ "<policy>"
    assert [%{type: :user, payload: %{"text" => "How many projects?"}}] = request.entries
  end

  test "an invalid spec is repaired once, and the repair turn is fed the problems by path" do
    outcome =
      run([{:text, [@unknown_entity]}, {:text, [@valid_reply]}], mode: :single_query)

    assert outcome.outcome == "answered"
    assert outcome.stop_reason == "single_query"
    assert outcome.iterations == 2

    assert [
             %{name: "single_query", ok: false, error: error, spec: nil},
             %{name: "single_query", ok: true}
           ] = outcome.tool_calls

    assert error =~ "from"

    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, repair}

    assert [
             %{type: :user, payload: %{"text" => "How many projects?"}},
             %{
               type: :assistant,
               payload: %{"content" => [%{"type" => "text", "text" => @unknown_entity}]}
             },
             %{type: :user, payload: %{"text" => correction}}
           ] = repair.entries

    assert correction =~ "did not give a query this gateway can run"
    assert correction =~ "from"
    assert correction =~ "one corrected JSON object"
  end

  test "two replies with no runnable query settle ungrounded, and the raw replies are kept" do
    outcome =
      run(
        [
          {:text, ["I cannot query that."]},
          {:text, [@unknown_entity]},
          {:text, [@valid_reply]}
        ],
        mode: :single_query
      )

    assert outcome.outcome == "ungrounded"
    assert outcome.stop_reason == "no_spec"
    assert outcome.iterations == 2

    # The evidence of what the model said, shown behind the page's warning.
    assert outcome.answer =~ "I cannot query that."
    assert outcome.answer =~ "nowhere"

    assert [%{ok: false}, %{ok: false}] = outcome.tool_calls

    # The third scripted turn is never reached: one repair, and no more.
    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, _repair}
    refute_receive {:ask_stub_request, _third}
  end

  test "a spec the executor refuses is repaired like a grammar problem" do
    # `projects` with a `where` naming a field it does not have parses at the
    # spec level only if the field exists; an unknown one is a spec problem,
    # so the executor's own refusals are reached by a valid spec that fails
    # to run. Either way the model gets one correction and one only.
    outcome =
      run(
        [
          {:text, [~s({"from": "projects", "limit": 0})]},
          {:text, [@valid_reply]}
        ],
        mode: :single_query
      )

    assert outcome.outcome == "answered"
    assert outcome.iterations == 2
  end

  ## auto: the fall-through

  test "auto falls through to a single query when the loop would answer ungrounded" do
    outcome =
      run(
        [
          {:text, ["I would query the requests table."]},
          {:text, ["Still no tool call here."]},
          {:text, [@valid_reply]}
        ],
        mode: :auto
      )

    assert outcome.outcome == "answered"
    assert outcome.stop_reason == "single_query"
    assert outcome.mode == "auto"
    # Two loop turns (the prose turn and its forced retry), then rung 3.
    assert outcome.iterations == 3

    # What the loop said is dropped; the answer is ixway's.
    assert outcome.answer =~ "Answered by one query"
    refute outcome.answer =~ "Still no tool call"
    assert [%{name: "single_query", ok: true}] = outcome.tool_calls

    # One question's cost is the cost of every turn it took.
    assert Decimal.equal?(outcome.cost.usd, Decimal.new("0.3"))
    assert outcome.cost.input_tokens == 300
    assert outcome.request_ids == []

    assert_receive {:ask_stub_request, _prose}
    assert_receive {:ask_stub_request, forced}
    assert forced.params[:tool_choice] == :required

    assert_receive {:ask_stub_request, single}
    assert single.tools == []
    assert single.system =~ "exactly one JSON object"

    # The page is told to drop what the loop streamed, so discarded prose
    # does not sit under the spinner while rung 3 runs.
    events = events()
    assert {:phase, :single_query} in events
    assert {:text_delta, "Still no tool call here."} in events

    assert Enum.find_index(events, &(&1 == {:phase, :single_query})) >
             Enum.find_index(events, &(&1 == {:text_delta, "Still no tool call here."}))
  end

  test "queued tool-phase text stays before fallback when hooks outrun the subscriber" do
    parent = self()
    first = "I would query the requests table."
    second = "Still no tool call here."

    emit = fn
      {:text_delta, ^first} = event ->
        send(parent, {:subscriber_paused, self()})

        receive do
          :resume_subscriber -> send(parent, {:ask_event, event})
        after
          5_000 -> raise "subscriber was not released"
        end

      event ->
        send(parent, {:ask_event, event})
    end

    task =
      Task.async(fn ->
        run(
          [
            {:text, [first]},
            {:text, [second]},
            fn request ->
              send(parent, {:fallback_dispatched, request.tools})
              {:text, [@valid_reply]}
            end
          ],
          mode: :auto,
          emit: emit
        )
      end)

    # This is a protocol barrier, not a sleep: the policy has advanced all
    # the way to the fallback request while its prior text is still queued.
    assert_receive {:subscriber_paused, subscriber}, 5_000
    assert_receive {:fallback_dispatched, []}, 5_000
    send(subscriber, :resume_subscriber)
    outcome = Task.await(task)
    assert outcome.outcome == "answered"
    assert outcome.iterations == 3
    assert Decimal.equal?(outcome.cost.usd, Decimal.new("0.3"))

    events = events()

    assert Enum.filter(events, &match?({:text_delta, _}, &1)) == [
             {:text_delta, first},
             {:text_delta, second}
           ]

    assert Enum.filter(events, &match?({:phase, _}, &1)) == [{:phase, :single_query}]
    assert for({:turn, %{iteration: iteration}} <- events, do: iteration) == [1, 2, 3]

    assert Enum.find_index(events, &(&1 == {:text_delta, second})) <
             Enum.find_index(events, &(&1 == {:phase, :single_query}))

    assert List.last(events) == {:stopped, :answered}
  end

  test "auto falls through from an emulated tool call too" do
    outcome =
      run(
        [
          {:text, ["I will look."]},
          {:text, [@emulated]},
          {:text, [@valid_reply]}
        ],
        mode: :auto
      )

    assert outcome.outcome == "answered"
    assert outcome.stop_reason == "single_query"
    refute outcome.answer =~ "$150"
  end

  test "auto does not fall through when the loop answered from a query" do
    outcome =
      run(
        [
          {:tool_call, "run_query", %{"query" => %{"from" => "projects"}}},
          {:text, ["One project.\nQueries run: 1"]},
          {:text, [@valid_reply]}
        ],
        mode: :auto
      )

    assert outcome.outcome == "answered"
    assert outcome.stop_reason == "stop"
    assert outcome.answer == "One project.\nQueries run: 1"

    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, _second}
    refute_receive {:ask_stub_request, _third}
  end

  test "auto does not fall through once the cost ceiling is reached" do
    outcome =
      run(
        [
          {:text, ["prose"]},
          {:text, ["more prose"]},
          {:text, [@valid_reply]}
        ],
        mode: :auto,
        limits: %{max_cost_usd: 0.15}
      )

    assert outcome.outcome == "budget_exceeded"
    assert outcome.iterations == 2

    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, _retry}
    refute_receive {:ask_stub_request, _third}
  end

  test "auto does not fall through once the iteration cap is reached" do
    outcome =
      run(
        [
          {:text, ["prose"]},
          {:text, ["more prose"]},
          {:text, [@valid_reply]}
        ],
        mode: :auto,
        limits: %{max_iterations: 2}
      )

    assert outcome.outcome == "iteration_limit"
    assert outcome.iterations == 2

    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, _retry}
    refute_receive {:ask_stub_request, _third}
  end

  test "tools mode never falls through: the ungrounded verdict stands" do
    outcome =
      run(
        [
          {:text, ["I would query the requests table."]},
          {:text, [@emulated]},
          {:text, [@valid_reply]}
        ],
        mode: :tools
      )

    assert outcome.outcome == "ungrounded"
    assert outcome.stop_reason == "emulated_tool_call"
    assert outcome.iterations == 2
    assert outcome.tool_calls == []

    assert_receive {:ask_stub_request, _first}
    assert_receive {:ask_stub_request, _retry}
    refute_receive {:ask_stub_request, _third}
  end

  ## The audit row

  test "the audit row records the mode, every spec attempted, and both phases' usage" do
    outcome =
      run(
        [
          {:text, ["I would query the requests table."]},
          {:text, ["Still no tool call here."]},
          {:text, [@unknown_entity]},
          {:text, [@valid_reply]}
        ],
        mode: :auto,
        limits: %{max_cost_usd: 1.0}
      )

    assert outcome.outcome == "answered"
    row = AskQuestions.get(outcome.question_id)

    assert row.outcome == "answered"
    assert row.stop_reason == "single_query"
    assert row.tool_calls["mode"] == "auto"

    assert [rejected, ran] = row.tool_calls["calls"]
    assert rejected["ok"] == false

    assert rejected["args"] == %{
             "query" => %{"from" => "nowhere", "aggregate" => [%{"count" => true}]}
           }

    assert rejected["error"] =~ "from"
    assert ran["ok"] == true
    assert ran["spec"]["from"] == "projects"
    assert is_binary(ran["result_id"])

    # Four turns of the same question: one settled cost, one row.
    assert row.iterations == 4
    assert row.input_tokens == 400
    assert row.output_tokens == 200
    assert Decimal.equal?(row.cost_usd, Decimal.new("0.4"))
    assert row.gateway_request_ids == []
  end

  test "a single_query question that finds no spec still writes its row" do
    outcome = run([{:text, ["no."]}, {:text, ["still no."]}], mode: :single_query)

    row = AskQuestions.get(outcome.question_id)
    assert row.outcome == "ungrounded"
    assert row.stop_reason == "no_spec"
    assert row.tool_calls["mode"] == "single_query"
    assert length(row.tool_calls["calls"]) == 2
    assert row.answer_text =~ "still no."
  end
end
