defmodule Ixway.Observe.Extract.Pilot.Runner do
  @moduledoc """
  Sequential, single-attempt offline evaluations with a durable intent journal.

  The fresh output directory is exclusive: an interrupted run is inspected,
  never resumed automatically. Each intent is fsynced before the evaluation and
  each result after it. Unknown-cost failures retain a declared reservation in
  the run's budget. Cost here is an operator-rate estimate, not a provider bill
  or a production ledger entry. There are no production writes or live caches.

  Each attempt runs in its own process with the profile's complete-call deadline.
  Late socket messages from a timed-out transport cannot enter the next attempt's
  mailbox. A deadline reserves unknown cost and does not retry the upstream call.
  """
  alias Ixway.Observe.Extract.Pilot.{Report, Schema}
  alias Ixway.Routing.Intelligence.{Client, Config}

  @doc "Writes and syncs a private JSON artifact, refusing to replace an existing file."
  @spec write_new!(path :: String.t(), value :: term()) :: :ok
  # Local CLI operators intentionally select these paths; no HTTP input reaches
  # this writer. Exclusive creation prevents overwriting an existing artifact.
  # sobelow_skip ["Traversal.FileModule"]
  def write_new!(path, value) do
    File.open!(path, [:write, :exclusive], fn file ->
      File.chmod!(path, 0o600)
      IO.binwrite(file, Jason.encode!(value, pretty: true))
      :file.sync(file)
    end)
  end

  @doc "Creates an exclusive owner-only directory for a fresh evaluation."
  @spec directory!(path :: String.t()) :: :ok
  # Explicit local CLI destination, created exclusively before any inference.
  # sobelow_skip ["Traversal.FileModule"]
  def directory!(path) do
    File.mkdir_p!(Path.dirname(Path.expand(path)))
    File.mkdir!(path)
    File.chmod!(path, 0o700)
  end

  @doc "Evaluates a frozen cohort sequentially with call and spend bounds, journaling each attempt."
  @spec evaluate(corpus :: map(), profile :: map(), directory :: String.t(), options :: keyword()) ::
          map()
  def evaluate(corpus, profile, directory, options \\ []) do
    schema = Keyword.get(options, :schema, corpus["schema"])
    soft = Keyword.get(options, :soft_products, false)
    max_calls = Keyword.get(options, :max_calls, 200)
    max_usd = Keyword.get(options, :max_usd, 0.05)
    reservation = Decimal.to_float(Decimal.new(profile["reservation_usd"]))
    evaluator = Keyword.get(options, :evaluator, &Client.evaluate/3)
    :ok = validate!(corpus, profile, schema, soft, max_calls, max_usd)
    directory!(directory)
    revision = Schema.fingerprint(schema, soft)

    write_new!(Path.join(directory, "manifest.json"), %{
      "corpus_hash" => Report.corpus_hash(corpus),
      "question_revision" => revision,
      "schema" => schema,
      "soft_products" => soft,
      "profile" => Map.drop(profile, ~w(credential api_key_ids cards)),
      "profile_revision" => Config.fingerprint(profile),
      "max_calls" => max_calls,
      "max_usd" => max_usd,
      "reservation_usd" => reservation,
      "execution" => %{
        "revision" => "isolated-attempt-v1",
        "deadline_ms" => profile["timeout_ms"]
      },
      "cost_basis" => "declared rates; offline artifact only; not invoice reconciled"
    })

    journal = Path.join(directory, "attempts.jsonl")
    write_new!(Path.join(directory, "review.json"), Report.review_template(corpus, schema, soft))
    initial = %{results: [], accounted: 0.0, reason: "complete", last_call: nil}

    state =
      Enum.reduce_while(corpus["items"], initial, fn item, acc ->
        cond do
          length(acc.results) >= max_calls ->
            {:halt, %{acc | reason: "call_limit"}}

          acc.accounted + reservation > max_usd ->
            {:halt, %{acc | reason: "budget_reservation"}}

          true ->
            questions = Schema.questions(item["kind"], schema, soft)
            wait(acc.last_call, profile["calls_per_minute"])

            append!(journal, %{
              "event" => "intent",
              "id" => item["id"],
              "state_hash" => item["state_hash"],
              "question_revision" => revision,
              "at" => DateTime.to_iso8601(DateTime.utc_now())
            })

            clock = System.monotonic_time(:millisecond)
            result = attempt(evaluator, profile, item["state"], questions)
            row = result_row(result, item, profile, System.monotonic_time(:millisecond) - clock)
            append!(journal, Map.put(row, "event", "result"))

            {:cont,
             %{
               acc
               | results: [row | acc.results],
                 accounted: acc.accounted + (row["cost_usd"] || reservation),
                 last_call: clock
             }}
        end
      end)

    results = Enum.reverse(state.results)

    artifact = %{
      "corpus_hash" => Report.corpus_hash(corpus),
      "question_revision" => revision,
      "stopped" => state.reason,
      "accounted_usd" => state.accounted,
      "results" => results
    }

    write_new!(Path.join(directory, "results.json"), artifact)
    write_new!(Path.join(directory, "report.json"), Report.run(corpus, results))
    artifact
  end

  defp attempt(evaluator, profile, state, questions) do
    task = Task.async(fn -> evaluator.(profile, state, questions) end)

    case Task.yield(task, profile["timeout_ms"]) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  defp validate!(corpus, profile, schema, soft, max_calls, max_usd) do
    {:ok, _schema} = Schema.validate(schema)
    {:ok, _profile} = Config.profile(profile)
    true = profile["enabled"]
    true = is_integer(max_calls) and max_calls in 1..500
    true = is_number(max_usd) and max_usd > 0 and max_usd <= 10
    true = corpus["format"] == "ixway.extraction-pilot-corpus.v1"
    true = is_list(corpus["items"]) and length(corpus["items"]) in 1..500
    true = Enum.uniq_by(corpus["items"], & &1["id"]) == corpus["items"]
    true = credential_available?(profile["credential"])
    true = Enum.all?(corpus["items"], &valid_item?(&1, profile, schema, soft))
    :ok
  end

  defp credential_available?(nil), do: true
  defp credential_available?(%{"env" => name}), do: System.get_env(name) not in [nil, ""]
  defp credential_available?(_secret), do: false

  defp valid_item?(%{"kind" => kind} = item, profile, schema, soft)
       when kind in ["turn", "session"] do
    questions = Schema.questions(kind, schema, soft)

    body = %{
      "model" => profile["model"],
      "state" => item["state"],
      "questions" => questions
    }

    (profile["residency"] == "local" or item["local_only"] == false) and
      is_binary(item["state"]) and item["state_hash"] == Config.fingerprint(item["state"]) and
      item["split"] in ~w(calibration evaluation) and
      byte_size(Jason.encode!(body)) <= profile["max_request_bytes"]
  end

  defp valid_item?(_item, _profile, _schema, _soft), do: false

  defp result_row({:ok, response}, item, profile, ms) do
    %{
      "id" => item["id"],
      "status" => "ok",
      "latency_ms" => ms,
      "model" => response["model"],
      "request_id" => response["request_id"],
      "answers" => response["answers"],
      "usage" => response["usage"],
      "cost_usd" => cost(response["usage"], profile["rates"])
    }
  end

  defp result_row({:error, reason}, item, _profile, ms) when is_atom(reason),
    do: %{
      "id" => item["id"],
      "status" => "error",
      "error" => to_string(reason),
      "latency_ms" => ms,
      "cost_usd" => nil
    }

  defp cost(%{"input_tokens" => input, "output_tokens" => output}, rates)
       when is_integer(input) and is_integer(output) do
    with input_rate when is_binary(input_rate) <- rates["input"],
         output_rate when is_binary(output_rate) <- rates["output"] do
      (input * Decimal.to_float(Decimal.new(input_rate)) +
         output * Decimal.to_float(Decimal.new(output_rate))) / 1_000_000
    else
      _ -> nil
    end
  end

  defp cost(_usage, _rates), do: nil

  # Derived solely from the exclusive operator-selected run directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp append!(path, value) do
    File.open!(path, [:append], fn file ->
      File.chmod!(path, 0o600)
      IO.binwrite(file, Jason.encode!(value) <> "\n")
      :file.sync(file)
    end)
  end

  defp wait(nil, _rpm), do: :ok

  defp wait(last, rpm) do
    remaining = ceil(60_000 / rpm) - (System.monotonic_time(:millisecond) - last)
    if remaining > 0, do: Process.sleep(remaining)
  end
end
