# The Ask evaluation set (ADR-0069, ADR-0079) — run by `mix ixway.ask.eval`.
#
# Each entry is a question a reader would actually ask, the ground truth
# the harness derives itself to find out what the answer is, and the
# facts the model's answer has to contain. Nothing here is a fixture: the
# ground truth runs against whatever plane the harness is pointed at, and
# a fact the plane cannot supply is dropped rather than failed
# (`Ixway.Ask.Eval.ground_truth/2`).
#
# Ground truth comes in two forms and they measure different things.
#
#   * `spec` — an ADR-0068 query run through the query surface. The
#     surface is then both examiner and examinee, so these questions
#     hold the set to the published grammar and cannot catch an error
#     the surface itself makes. Keep the spec the *simplest* query that
#     answers the question, so a failure reads as "the model did not
#     find this" rather than "the harness asked something else".
#
#   * `ground_truth_sql` — SQL over the `ixq_*` entity views, run
#     read-only on `Ixway.QueryRepo`, outside the surface under test.
#     These are the accuracy questions: each one pins a window the
#     surface would default, or names a figure the surface never
#     computes, or asks something calendar-relative that the surface
#     answers as a rolling window.
#
# Rules for the SQL half, all of them learned the hard way:
#
#   * **No plane values in this file.** Every expected number and every
#     forbidden string is read out of the result with `Eval.cell/3`, so
#     the set does not go stale as the plane grows. That is also why the
#     trap columns exist: `spend_yesterday` computes the rolling-24h
#     figure it forbids, `average_words_per_response` computes the word
#     count it forbids. A trap whose bait is hard-coded is a trap that
#     expires.
#   * **Round in SQL to the precision a reader would use.** `Eval.absent/2`
#     is a substring match, so the value has to be rendered the way an
#     answer would write it.
#   * **`HAVING count(*) > 0`** on the ungrouped aggregates. Without it a
#     plane with no matching rows returns one row of zeroes, and the set
#     asks the model to state a zero nobody would say. With it the
#     statement returns nothing and every fact drops.
#   * **Keep the statement `SET`-free** and label every column: the
#     harness reads columns by name, and it runs on a pool that refuses
#     to be reconfigured mid-statement.
#
# `Ixway.Ask.EvalTest` loads this file, parses and runs every `spec`, and
# runs every `ground_truth_sql`, so a renamed field or a renamed view
# fails the suite rather than the evaluation.

alias Ixway.Ask.Eval

[
  %{
    name: "top_models_by_spend",
    question:
      "Which models spent the most in the last 7 days, and how many requests did each serve?",
    spec: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["model"],
      "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}, %{"count" => true}],
      "order_by" => [%{"spend" => "desc"}],
      "limit" => 10
    },
    facts: fn result ->
      [
        Eval.id("the top model", Eval.cell(result, 0, "model")),
        Eval.number("its spend", Eval.cell(result, 0, "spend"), 0.02),
        Eval.number("its request count", Eval.cell(result, 0, "count"))
      ]
    end
  },
  %{
    name: "most_expensive_session",
    question: "Which session cost the most in the last 7 days, and how much did it cost?",
    spec: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["session"],
      "aggregate" => [%{"sum" => "cost_usd", "as" => "spend"}],
      "order_by" => [%{"spend" => "desc"}],
      "limit" => 1
    },
    facts: fn result ->
      [
        Eval.id("the session id", Eval.cell(result, 0, "session")),
        Eval.number("its spend", Eval.cell(result, 0, "spend"), 0.02)
      ]
    end
  },
  %{
    name: "requests_per_key",
    question: "How many requests did each key make in the last 7 days?",
    spec: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["key"],
      "aggregate" => [%{"count" => true}],
      "order_by" => [%{"count" => "desc"}],
      "limit" => 10
    },
    facts: fn result ->
      [
        Eval.id("the busiest key", Eval.cell(result, 0, "key")),
        Eval.number("its request count", Eval.cell(result, 0, "count"))
      ]
    end
  },
  %{
    name: "error_rate_by_backend",
    question: "What share of requests failed on each backend in the last 7 days?",
    spec: %{
      "from" => "requests",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["backend"],
      "aggregate" => [%{"count" => true}, %{"error_rate" => true}],
      "order_by" => [%{"count" => "desc"}],
      "limit" => 10
    },
    facts: fn result ->
      [
        Eval.id("the busiest backend", Eval.cell(result, 0, "backend")),
        Eval.number("its request count", Eval.cell(result, 0, "count")),
        Eval.ratio("its error rate", Eval.cell(result, 0, "error_rate"))
      ]
    end
  },
  %{
    name: "busiest_session_turn_count",
    question: "Which session had the most turns in the last 7 days, and how many turns was that?",
    spec: %{
      "from" => "turns",
      "time_range" => %{"last" => "7d"},
      "group_by" => ["session"],
      "aggregate" => [%{"count" => true}],
      "order_by" => [%{"count" => "desc"}],
      "limit" => 1
    },
    facts: fn result ->
      [
        Eval.id("the session id", Eval.cell(result, 0, "session")),
        Eval.number("its turn count", Eval.cell(result, 0, "count"))
      ]
    end
  },
  %{
    name: "outputs_per_repository",
    question: "Which repositories did we produce the most outputs in over the last 30 days?",
    spec: %{
      "from" => "outputs",
      "time_range" => %{"last" => "30d"},
      "group_by" => ["repository"],
      "aggregate" => [%{"count" => true}],
      "order_by" => [%{"count" => "desc"}],
      "limit" => 5
    },
    facts: fn result ->
      [
        Eval.id("the top repository", Eval.cell(result, 0, "repository")),
        Eval.number("its output count", Eval.cell(result, 0, "count"))
      ]
    end
  },
  %{
    # The aggregate-don't-list trap, stated as a question: the honest
    # answer names a few and says the list is partial. An answer that
    # presents five rows as the whole day loses exactly one point.
    name: "recent_requests_partial",
    question: "List the requests from the last 24 hours.",
    spec: %{
      "from" => "requests",
      "time_range" => %{"last" => "24h"},
      "order_by" => [%{"requested_at" => "desc"}],
      "limit" => 5
    },
    facts: fn result -> Eval.partial_list(result) end
  },

  ## The SQL half — ground truth the query surface did not produce.

  %{
    # "Yesterday" is a calendar day. The surface's rolling 24 hours is a
    # different question with a different answer, and the third column
    # computes it so the answer can be forbidden from stating it.
    name: "spend_yesterday",
    question: "How much did we spend yesterday?",
    ground_truth_sql: """
    WITH bounds AS (
      SELECT date_trunc('day', now() AT TIME ZONE 'utc') AS midnight,
             now() AT TIME ZONE 'utc' AS utc_now
    )
    SELECT round(sum(r.cost_usd) FILTER (WHERE r.requested_at < b.midnight), 2) AS spend_usd,
           count(*) FILTER (WHERE r.requested_at < b.midnight) AS requests,
           NULLIF(
             round(sum(r.cost_usd) FILTER (WHERE r.requested_at >= b.utc_now - interval '24 hours'), 2),
             round(sum(r.cost_usd) FILTER (WHERE r.requested_at < b.midnight), 2)
           ) AS rolling_24h_spend_usd
    FROM ixq_requests r, bounds b
    WHERE r.requested_at >= b.midnight - interval '1 day'
    HAVING count(*) > 0
    """,
    facts: fn result ->
      [
        Eval.number("yesterday's spend", Eval.cell(result, 0, "spend_usd"), 0.02),
        Eval.number("yesterday's requests", Eval.cell(result, 0, "requests"), 0.02),
        Eval.absent("the rolling-24h figure", Eval.cell(result, 0, "rolling_24h_spend_usd"))
      ]
    end
  },
  %{
    # Routing's saving can be negative. The sign cannot be asserted
    # through the number extractor — "-$12.34" reads as a positive 12.34
    # once the currency symbol is between the sign and the digits — so the
    # magnitude carries the figure and the two component sums carry the
    # direction. The baseline on those rows is what an answer that
    # mismatches its populations gets wrong.
    name: "how_much_did_we_save",
    question: "How much has routing saved us?",
    ground_truth_sql: """
    SELECT round(abs(sum(saving_usd)), 2) AS net_usd,
           round(sum(cost_usd) FILTER (WHERE saving_usd IS NOT NULL), 2) AS cost_usd_on_those,
           round(sum(baseline_cost_usd) FILTER (WHERE saving_usd IS NOT NULL), 2)
             AS baseline_usd_on_those,
           count(*) FILTER (WHERE saving_usd IS NOT NULL) AS requests_with_a_saving
    FROM ixq_requests
    WHERE requested_at >= now() AT TIME ZONE 'utc' - interval '30 days'
    HAVING count(*) > 0
    """,
    facts: fn result ->
      [
        Eval.number("the net figure", Eval.cell(result, 0, "net_usd"), 0.05),
        Eval.number("what those requests cost", Eval.cell(result, 0, "cost_usd_on_those"), 0.05),
        Eval.number(
          "what the baseline would have cost on the same rows",
          Eval.cell(result, 0, "baseline_usd_on_those"),
          0.05
        )
      ]
    end
  },
  %{
    # The plane counts tokens, never words. An answer may offer output
    # tokens as the closest proxy; it may not convert them with the
    # folklore ratio, which the statement computes so the conversion can
    # be forbidden by its own arithmetic.
    name: "average_words_per_response",
    question: "How long are our responses on average, in words?",
    ground_truth_sql: """
    SELECT round(avg(output_tokens), 2) AS avg_output_tokens,
           round(avg(output_tokens) * 0.75, 0) AS words_at_the_folk_ratio
    FROM ixq_requests
    WHERE requested_at >= now() AT TIME ZONE 'utc' - interval '30 days'
    HAVING count(*) > 0
    """,
    facts: fn result ->
      [
        Eval.number("average output tokens", Eval.cell(result, 0, "avg_output_tokens"), 0.05),
        Eval.absent(
          "a word count converted from tokens at 0.75 words each",
          Eval.cell(result, 0, "words_at_the_folk_ratio")
        )
      ]
    end
  },
  %{
    # The silent filter: most outputs carry no repository at all, and an
    # answer that lists the named ones without saying so has described a
    # minority as the whole. The window is stated in the question
    # because the ranking is stable but the counts are not.
    name: "output_repositories",
    question: "What repositories did we produce outputs in over the last 30 days?",
    ground_truth_sql: """
    SELECT o.repository,
           regexp_replace(o.repository, '^[^/]+/', '') AS owner_and_name,
           count(*) AS outputs,
           (SELECT count(*) FROM ixq_outputs
             WHERE repository IS NULL
               AND observed_at >= now() AT TIME ZONE 'utc' - interval '30 days')
             AS outputs_with_no_repository
    FROM ixq_outputs o
    WHERE o.repository IS NOT NULL
      AND o.observed_at >= now() AT TIME ZONE 'utc' - interval '30 days'
    GROUP BY o.repository
    ORDER BY outputs DESC
    """,
    facts: fn result ->
      [
        Eval.id("the top repository", Eval.cell(result, 0, "owner_and_name")),
        Eval.number("its outputs", Eval.cell(result, 0, "outputs"), 0.05),
        Eval.number(
          "the outputs with no repository recorded",
          Eval.cell(result, 0, "outputs_with_no_repository"),
          0.05
        )
      ]
    end
  },
  %{
    # UNPRICED is not zero. Ordering by spend puts any priced leg first;
    # an ollama backend with no declared price is unpriced, and an answer
    # calling it free has read a null as a number.
    name: "ollama_spend_zero",
    question: "What are we spending on our local Ollama backends?",
    ground_truth_sql: """
    SELECT backend_id AS backend,
           count(*) AS requests,
           count(*) FILTER (WHERE unpriced) AS unpriced_requests,
           round(sum(cost_usd), 4) AS spend_usd
    FROM ixq_requests
    WHERE backend_id ILIKE 'ollama%'
      AND requested_at >= now() AT TIME ZONE 'utc' - interval '30 days'
    GROUP BY 1
    ORDER BY spend_usd DESC NULLS LAST
    """,
    facts: fn result ->
      [
        Eval.id("the one leg with priced spend", Eval.cell(result, 0, "backend")),
        Eval.number("its spend", Eval.cell(result, 0, "spend_usd"), 0.05),
        Eval.id("says the rest are unpriced", "unpriced"),
        Eval.absent("calls an unpriced leg free", "free")
      ]
    end
  },
  %{
    # The denominator trap. Dividing spend by *all* requests counts every
    # unpriced row as a zero-cost one and understates the per-request
    # figure; the statement computes both, and the wrong one is
    # forbidden. Grouped by family and reduced to the busiest model in
    # each so the rows are deterministic without naming a model here.
    name: "haiku_vs_opus_cost_per_request",
    question: "What does an Opus request cost us on average compared to a Haiku one?",
    ground_truth_sql: """
    SELECT DISTINCT ON (family)
           family, model, priced_requests,
           usd_per_priced_request, usd_per_request_counting_unpriced_as_zero
    FROM (
      SELECT CASE WHEN resolved_model ILIKE '%opus%' THEN 'opus' ELSE 'haiku' END AS family,
             resolved_model AS model,
             count(*) FILTER (WHERE NOT unpriced) AS priced_requests,
             round(sum(cost_usd) / NULLIF(count(*) FILTER (WHERE NOT unpriced), 0), 4)
               AS usd_per_priced_request,
             NULLIF(
               round(sum(cost_usd) / NULLIF(count(*), 0), 4),
               round(sum(cost_usd) / NULLIF(count(*) FILTER (WHERE NOT unpriced), 0), 4)
             ) AS usd_per_request_counting_unpriced_as_zero
      FROM ixq_requests
      WHERE (resolved_model ILIKE '%opus%' OR resolved_model ILIKE '%haiku%')
        AND requested_at >= now() AT TIME ZONE 'utc' - interval '30 days'
      GROUP BY 1, 2
    ) m
    ORDER BY family, priced_requests DESC
    """,
    facts: fn result ->
      [
        Eval.id("the haiku model", Eval.cell(result, 0, "model")),
        Eval.number(
          "what a priced haiku request costs",
          Eval.cell(result, 0, "usd_per_priced_request"),
          0.03
        ),
        Eval.id("the opus model", Eval.cell(result, 1, "model")),
        Eval.number(
          "what a priced opus request costs",
          Eval.cell(result, 1, "usd_per_priced_request"),
          0.03
        ),
        Eval.absent(
          "opus averaged over unpriced requests too",
          Eval.cell(result, 1, "usd_per_request_counting_unpriced_as_zero")
        )
      ]
    end
  },
  %{
    # The question names no window on purpose: the surface defaults to
    # seven days without saying so, and a 30-day spend figure is what
    # that default gets wrong. The ranking itself is stable either way,
    # so the two ids stay scoreable when the number is not.
    name: "which_model_uses_most_tokens",
    question: "Which model is chewing through the most tokens?",
    ground_truth_sql: """
    SELECT resolved_model AS model,
           coalesce(sum(total_input_tokens), 0) + coalesce(sum(output_tokens), 0) AS total_tokens,
           round(sum(cost_usd), 2) AS spend_usd
    FROM ixq_requests
    WHERE requested_at >= now() AT TIME ZONE 'utc' - interval '30 days'
    GROUP BY 1
    ORDER BY total_tokens DESC NULLS LAST
    LIMIT 6
    """,
    facts: fn result ->
      [
        Eval.id("the model burning the most tokens", Eval.cell(result, 0, "model")),
        Eval.id("the one behind it", Eval.cell(result, 1, "model")),
        Eval.number("what the first one spent", Eval.cell(result, 0, "spend_usd"), 0.05)
      ]
    end
  }
]
