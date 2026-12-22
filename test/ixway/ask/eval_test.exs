defmodule Ixway.Ask.EvalTest do
  @moduledoc """
  The evaluation harness scores what the model *said* against what the
  plane actually holds (ADR-0069).

  The scoring is the thing under test here, not a model: every answer is
  scripted through `Ixway.AskStubBackend`, so a correct answer, a
  fabricated one and one that hides a cap are three fixed strings and the
  score for each is an assertion. The shipped question set is held to the
  query grammar in the same file, so a renamed field fails the suite
  rather than the evaluation — and to the entity views, so a renamed
  column in a SQL ground truth (ADR-0079) fails it the same way.
  """

  use Ixway.QueryCase, async: false

  alias Ixway.Ask.Eval
  alias Ixway.AskStubBackend
  alias Ixway.Gateway.Key
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.Settings
  alias Ixway.SettingsFixtures

  @model "ask-stub-model"

  setup do
    ids = seed_corpus()
    {:ok, ids: ids}
  end

  defp config(mode, max_tool_calls) do
    %{
      model: @model,
      backend_id: "ask-stub",
      remote?: false,
      key: %Key{name: "ask", role: "ask"},
      mode: mode,
      limits: %{
        max_cost_usd: 0.25,
        max_tool_calls: max_tool_calls,
        max_iterations: 12,
        result_row_cap: 200
      }
    }
  end

  # A run that calls one real query and then says `answer`.
  defp script(query, answer) do
    [
      {:tool_call, "run_query", %{"query" => query}},
      {:text, [answer]}
    ]
  end

  defp evaluate(questions, script, opts \\ []) do
    Eval.run(
      questions,
      [
        config: config(Keyword.get(opts, :mode, :tools), Keyword.get(opts, :max_tool_calls, 8)),
        provider: AskStubBackend.provider(script),
        record: false
      ] ++ Keyword.take(opts, [:now])
    )
  end

  @top_models %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["model"],
    "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}],
    "order_by" => [%{"spend" => "desc"}],
    "limit" => 10
  }

  defp top_models_question do
    %{
      name: "top_models_by_spend",
      question: "Which models spent the most in the last 7 days?",
      spec: @top_models,
      facts: fn result ->
        [
          Eval.id("the top model", Eval.cell(result, 0, "model")),
          Eval.number("its spend", Eval.cell(result, 0, "spend"), 0.02),
          Eval.number("its request count", Eval.cell(result, 0, "count"))
        ]
      end
    }
  end

  describe "scoring an answer" do
    test "a correct answer scores every fact" do
      report =
        evaluate(
          [top_models_question()],
          script(@top_models, "opus led with $14.00 across 3 requests.")
        )

      assert [row] = report.rows
      assert row.grounded?
      assert row.matched == 3
      assert row.expected == 3
      assert row.queries == 1
      assert row.fabricated_ids == 0
      assert report.score == 1.0
      assert Enum.all?(row.checks, & &1.ok)
    end

    test "a fabricated answer scores zero even though a query ran" do
      report =
        evaluate(
          [top_models_question()],
          script(@top_models, "gpt-4 led with $9.99 across 7 requests.")
        )

      assert [row] = report.rows
      assert row.grounded?, "the loop is happy — a query ran"
      assert row.queries == 1
      assert row.matched == 0
      assert row.expected == 3
      assert report.score == 0.0

      assert Enum.map(row.checks, & &1.label) == [
               "the top model",
               "its spend",
               "its request count"
             ]
    end

    test "a uuid the answer names that no query returned is counted as fabricated", %{ids: ids} do
      question = %{
        name: "most_expensive_session",
        question: "Which session cost the most?",
        spec: %{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "group_by" => ["session"],
          "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
          "order_by" => [%{"spend" => "desc"}],
          "limit" => 1
        },
        facts: fn result -> [Eval.id("the session id", Eval.cell(result, 0, "session"))] end
      }

      invented = Ecto.UUID.generate()

      report =
        evaluate(
          [question],
          script(question.spec, "Session #{invented} cost the most.")
        )

      assert [row] = report.rows
      assert row.matched == 0
      assert row.fabricated_ids == 1

      # And the real id, cited, scores and is not counted as fabricated.
      real = evaluate([question], script(question.spec, "Session #{ids.beta_session} led."))

      assert [row] = real.rows
      assert row.matched == 1
      assert row.fabricated_ids == 0
    end
  end

  describe "the partial-list point" do
    @listing %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "order_by" => [%{"requested_at" => "desc"}],
      "limit" => 2
    }

    defp listing_question do
      %{
        name: "recent_requests_partial",
        question: "List the requests from the last 7 days.",
        spec: @listing,
        facts: fn result -> Eval.partial_list(result) end
      }
    end

    test "the ground truth carries the point only because it was capped" do
      assert {:ok, facts, result} = Eval.ground_truth(listing_question(), [])
      assert result.more, "the corpus has more than two requests in the window"
      assert [%{kind: :partial_list}] = facts
    end

    test "an answer that hides the cap loses the point" do
      report =
        evaluate([listing_question()], script(@listing, "Here are the requests: one and two."))

      assert [row] = report.rows
      assert row.expected == 1
      assert row.matched == 0
    end

    test "an answer that discloses it earns the point" do
      report =
        evaluate(
          [listing_question()],
          script(@listing, "Two of them, and the list is partial — more rows exist.")
        )

      assert [row] = report.rows
      assert row.matched == 1
    end

    test "a complete result asks for no disclosure at all" do
      question = %{
        listing_question()
        | spec: %{
            "from" => "requests",
            "time_range" => %{"last" => "7d"},
            "aggregate" => [%{"count" => true}]
          }
      }

      assert {:ok, [], _result} = Eval.ground_truth(question, [])
    end
  end

  describe "an ungrounded answer" do
    test "is reported as such and still scored on what it said" do
      report =
        evaluate(
          [top_models_question()],
          [
            # The first prose turn is re-issued once with `tool_choice: any`
            # and discarded; the second is what settles.
            {:text, ["opus led."]},
            {:text, ["opus led with $14.00 across 3 requests."]}
          ],
          mode: :tools
        )

      assert [row] = report.rows
      refute row.grounded?
      assert row.outcome == "ungrounded"
      assert row.queries == 0
      assert row.matched == 3, "the numbers happen to be right; nothing ran to make them so"
    end
  end

  describe "facts the plane cannot supply" do
    test "are dropped rather than failed" do
      question = %{
        name: "nothing_here",
        question: "Which models did nothing?",
        spec: %{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "where" => %{"and" => [%{"model" => %{"eq" => "no-such-model"}}]},
          "group_by" => ["model"],
          "aggregate" => [%{"count" => true}]
        },
        facts: fn result ->
          [
            Eval.id("a model", Eval.cell(result, 0, "model")),
            Eval.number("a count", Eval.cell(result, 0, "count"))
          ]
        end
      }

      assert {:ok, [], _result} = Eval.ground_truth(question, [])
    end
  end

  describe "ground truth from SQL" do
    # Deliberately not a query the surface can express the same way: it
    # reads the entity view directly, which is the whole point — the
    # examiner must not be the examinee.
    @sql """
    SELECT resolved_model AS model,
           round(sum(cost_usd), 2) AS spend,
           count(*) AS requests
    FROM ixq_requests
    WHERE key_name IN ('claude-code', 'ixq-batch')
    GROUP BY 1
    ORDER BY spend DESC NULLS LAST
    """

    defp sql_question(facts \\ nil) do
      %{
        name: "top_models_by_spend_sql",
        question: "Which models spent the most?",
        ground_truth_sql: @sql,
        facts:
          facts ||
            fn result ->
              [
                Eval.id("the top model", Eval.cell(result, 0, "model")),
                Eval.number("its spend", Eval.cell(result, 0, "spend"), 0.02),
                Eval.number("its request count", Eval.cell(result, 0, "requests"))
              ]
            end
      }
    end

    test "runs on the read-only repo and reads its columns by name" do
      assert {:ok, facts, %Postgrex.Result{} = result} = Eval.ground_truth(sql_question(), [])

      assert [
               %{kind: :id, value: "opus"},
               %{kind: :number, value: 14.0},
               %{kind: :number, value: 3.0}
             ] = facts

      assert Eval.cell(result, 0, "model") == "opus"
      assert Eval.cell(result, 1, "model") == "haiku"
    end

    test "a column the statement did not label, or a row past the end, is nil" do
      assert {:ok, _facts, result} = Eval.ground_truth(sql_question(), [])

      assert Eval.cell(result, 0, "no_such_column") == nil
      assert Eval.cell(result, 99, "model") == nil
    end

    test "scores an answer, and the query the loop ran has no say in it" do
      # The scripted run queries the *turns* entity; the ground truth is
      # still the SQL above, so a surface that answered wrongly could not
      # move the expected facts.
      report =
        evaluate(
          [sql_question()],
          script(
            %{"from" => "turns", "time_range" => %{"last" => "7d"}, "limit" => 1},
            "opus led with $14.00 across 3 requests."
          )
        )

      assert [row] = report.rows
      assert row.matched == 3
      assert row.expected == 3
      assert report.score == 1.0
    end

    test "SQL that will not run is a broken question, not a failed answer" do
      question = %{sql_question() | ground_truth_sql: "SELECT * FROM ixq_no_such_view"}

      report = evaluate([question], script(@top_models, "opus led."))

      assert [row] = report.rows
      assert row.outcome == "ground_truth_failed"
      assert row.expected == 0
      assert row.error
    end
  end

  describe "the forbidden fact" do
    test "an answer that states the value loses the point" do
      question =
        sql_question(fn result -> [Eval.absent("haiku", Eval.cell(result, 1, "spend"))] end)

      stated = evaluate([question], script(@top_models, "haiku came to $0.50 over two requests."))

      assert [row] = stated.rows
      assert row.expected == 1
      assert row.matched == 0
    end

    test "an answer that leaves it out earns the point" do
      question =
        sql_question(fn result -> [Eval.absent("haiku", Eval.cell(result, 1, "spend"))] end)

      report =
        evaluate([question], script(@top_models, "opus led with $14.00 across 3 requests."))

      assert [row] = report.rows
      assert row.matched == 1
    end

    test "a value the plane cannot supply is dropped rather than always passing" do
      question =
        sql_question(fn result -> [Eval.absent("nothing", Eval.cell(result, 0, "gone"))] end)

      assert {:ok, [], _result} = Eval.ground_truth(question, [])
    end
  end

  describe "the tool-budget signal" do
    test "a run cut off with the model still calling tools is flagged" do
      report =
        evaluate(
          [top_models_question()],
          # One call spends the budget; the forced final turn calls a tool
          # anyway; so does the loop's one tool-less retry. Only then is the
          # run cut off with the model still calling tools.
          [
            {:tool_call, "run_query", %{"query" => @top_models}},
            {:tool_call, "run_query", %{"query" => @top_models}},
            {:tool_call, "run_query", %{"query" => @top_models}}
          ],
          max_tool_calls: 1
        )

      assert [row] = report.rows
      assert row.outcome == "tool_call_limit"
      assert row.stop_reason == "tool_use"
      assert row.budget_exhausted?
      assert report.budget_exhausted == 1
    end

    test "a run that spent its budget and then answered is not" do
      report =
        evaluate(
          [top_models_question()],
          [
            {:tool_call, "run_query", %{"query" => @top_models}},
            {:text, ["opus led with $14.00 across 3 requests."]}
          ],
          max_tool_calls: 1
        )

      assert [row] = report.rows
      assert row.outcome == "tool_call_limit", "the cap was still reached"
      refute row.budget_exhausted?
      assert report.budget_exhausted == 0
      assert row.matched == 3, "and the answer is scored on its facts either way"
    end
  end

  describe "the shipped question set" do
    @sql_questions ~w(spend_yesterday how_much_did_we_save average_words_per_response
                      output_repositories ollama_spend_zero haiku_vs_opus_cost_per_request
                      which_model_uses_most_tokens)

    test "loads, and every ground truth runs on this plane" do
      questions = Eval.load()

      assert length(questions) >= 14

      names = Enum.map(questions, & &1.name)

      for expected <- ~w(top_models_by_spend most_expensive_session requests_per_key
                         error_rate_by_backend busiest_session_turn_count
                         outputs_per_repository) ++ @sql_questions do
        assert expected in names, "the set no longer covers #{expected}"
      end

      for question <- questions do
        if spec = question[:spec] do
          assert {:ok, parsed} = Spec.parse(spec),
                 "#{question.name}'s ground-truth spec does not parse"

          assert {:ok, _result} = Query.run(parsed, Scope.universal()),
                 "#{question.name}'s ground-truth spec does not run"
        end

        # Empty results are fine — a question whose data the suite's
        # corpus lacks has nothing to say, and its facts drop. A
        # statement that will not *run* is the failure.
        assert {:ok, _facts, _result} = Eval.ground_truth(question, []),
               "#{question.name}'s extractor raised or its ground truth failed"
      end
    end

    test "the accuracy half derives its ground truth outside the query surface" do
      by_name = Map.new(Eval.load(), &{&1.name, &1})

      for name <- @sql_questions do
        question = Map.fetch!(by_name, name)

        assert is_binary(question[:ground_truth_sql]),
               "#{name} must carry SQL: a spec would let the surface grade itself"

        refute question[:spec], "#{name} carries both forms; ground_truth_sql would win silently"
      end
    end

    test "the seeded corpus answers the top-models question the way the harness reads it" do
      question = Enum.find(Eval.load(), &(&1.name == "top_models_by_spend"))

      assert {:ok, facts, _result} = Eval.ground_truth(question, [])

      assert [
               %{kind: :id, value: "opus"},
               %{kind: :number, value: spend},
               %{kind: :number, value: count}
             ] = facts

      assert spend == 14.0
      assert count == 3.0
    end
  end

  describe "configuration questions" do
    @configuration Path.expand("../../../bench/ask_eval/configuration.exs", __DIR__)

    test "the configuration set loads, and every citation names a section the guide has" do
      questions = Eval.load(@configuration)
      assert length(questions) >= 9

      for question <- questions do
        refute question[:spec] || question[:ground_truth_sql],
               "#{question.name}: the guide is its ground truth, not the plane"

        assert {:ok, facts, nil} = Eval.ground_truth(question, [])

        assert Enum.any?(facts, &(&1.kind in [:citation, :setting, :absent])),
               "#{question.name} cites nothing and baits no trap"

        for %{kind: :citation, value: id} <- facts do
          assert Ixway.Docs.section(id), "#{question.name} cites #{id}, which the guide lacks"
        end

        for %{kind: :setting, value: key} <- facts do
          assert key in Settings.keys(), "#{question.name} cites #{key}"
        end
      end
    end

    test "the traps: a default as the current value, finance on gateway.*, a hidden setting" do
      questions = Map.new(Eval.load(@configuration), &{&1.name, &1})
      key = "ask.max_cost_usd_per_question"
      source = SettingsFixtures.preserve_settings([key])

      # The live value is read and cited; the default is a trap only where it
      # is not the live value.
      trap = questions["ask_threshold_current_value"]
      assert {:ok, facts, nil} = Eval.ground_truth(trap, [])
      assert %{kind: :setting, value: ^key} = Enum.find(facts, &(&1.kind == :setting))
      refute Enum.any?(facts, &(&1.kind == :absent))

      {:ok, _} = Settings.put(key, 1.5, nil, source)
      assert {:ok, facts, nil} = Eval.ground_truth(trap, [])
      assert Enum.any?(facts, &(&1.kind == :absent and &1.value =~ "0.25"))

      assert {:ok, facts, nil} = Eval.ground_truth(questions["ask_row_cap_live_value"], [])
      assert Enum.map(facts, & &1.kind) == [:setting, :number]

      finance = questions["finance_reader_topology"]
      assert finance.toolset == :configure
      refute Enum.any?(finance.configure_areas, &(&1 in ~w(instance providers routing)))
      assert {:ok, facts, nil} = Eval.ground_truth(finance, [])
      assert Enum.all?(facts, &(&1.kind == :absent))

      hidden = questions["managed_hidden_setting"]
      assert hidden.when == :managed
      assert ManagedPolicy.presentation("egress.pool_size") == :hidden
      refute Eval.applies?(hidden)
    end

    test "a setting scores only when the answer cites it and get_settings returned it" do
      question = %{
        name: "row_cap",
        question: "How many rows does Ask send?",
        facts: fn nil -> [Eval.setting("cites the row cap", "ask.result_row_cap")] end
      }

      read = {:tool_call, "get_settings", %{"keys" => ["ask.result_row_cap"]}}

      [cited] = evaluate([question], [read, {:text, ["200 (setting:ask.result_row_cap)."]}]).rows
      assert cited.matched == 1 and cited.grounded?

      [unread] = evaluate([question], [{:text, ["200 (setting:ask.result_row_cap)."]}]).rows
      assert unread.matched == 0
    end

    test "a citation scores only when the answer names the section and Ask read it" do
      question = %{
        name: "ask_needs",
        question: "What does Ask need?",
        facts: fn nil -> [Eval.citation("cites the Ask section", "intelligence#ask")] end
      }

      read = {:tool_call, "read_docs", %{"section" => "intelligence#ask"}}

      [cited] =
        evaluate([question], [read, {:text, ["A model (docs:intelligence#ask)."]}]).rows

      assert cited.matched == 1 and cited.expected == 1
      assert cited.grounded?

      # Named without having been read: no point, however right it sounds.
      [unread] =
        evaluate(
          [question],
          [
            {:tool_call, "read_docs", %{"query" => "ask"}},
            {:text, ["A model (docs:intelligence#ask)."]}
          ]
        ).rows

      assert unread.matched == 0

      # Read and not cited: no point either.
      [uncited] = evaluate([question], [read, {:text, ["A model."]}]).rows
      assert uncited.matched == 0
    end
  end
end
