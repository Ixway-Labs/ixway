defmodule Ixway.Demo.Extraction do
  @moduledoc """
  Bounded offline extraction through the normal worker, normalization and anchors.

  Exact stored digests are admitted only after their source content matches the
  authored catalog. Turns and selected calls finish before session digests are
  built. Sessions must pass the ordinary quiet-window gate before any label job
  is created. Only the owned dataset's jobs may be pending on this inert runtime.
  A snooze, cancellation or failed job is an incomplete phase, never coverage.
  Repeating the phase uses the ordinary digest memo and additive anchors.
  """
  import Ecto.Query
  alias Ixway.Demo.{Catalog, ExtractionBackend, Replay, Safety}
  alias Ixway.Observe.{Agent, Message, RequestRecord, Session, Sessions, ToolCall}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    CallSelection,
    Detectors,
    Digest,
    Eligibility,
    LabeledCall,
    LabeledSession,
    LabeledTurn,
    SessionDigest,
    SessionInsight,
    TurnInsight
  }

  alias Ixway.Repo

  @pending ~w(available scheduled retryable executing)
  @worker "Ixway.Observe.Extract.Worker"

  @doc "Drains fixture extraction jobs using only labels registered for the replay's exact inputs."
  @spec run(context :: Safety.context(), replay :: map(), opts :: keyword()) ::
          {:ok, map()} | {:error, term()}
  def run(context, replay, opts \\ []) do
    with :ok <- options(opts) do
      Safety.with_fixture_extraction(context, fn -> run_owned(context, replay, opts) end)
    end
  end

  defp run_owned(context, replay, opts) do
    with :ok <- Safety.validate_context(context, phase: :extraction),
         {:ok, sources} <- sources(context, replay),
         :ok <- settled_sessions(sources),
         {:ok, turns, calls} <- eligible(sources),
         :ok <- owned_jobs(turns, calls, Map.keys(sources)),
         true <-
           length(turns) + length(calls) + map_size(sources) <=
             Keyword.get(opts, :max_jobs, 10_000),
         {:ok, entries} <- entries(turns, calls, sources),
         {:ok, registry} <- ExtractionBackend.registry(entries) do
      snapshot = pending()

      try do
        ExtractionBackend.with_registry(registry, fn ->
          with {:ok, first} <- drain(turns, calls, []),
               {:ok, session_entries, skipped} <- session_entries(sources),
               {:ok, session_registry} <- ExtractionBackend.registry(entries ++ session_entries) do
            # Replace the immutable registry between the two synchronous drains.
            # The first callback has returned before the session registry is used.
            {:continue_sessions, session_registry, first, skipped}
          end
        end)
        |> finish_sessions(context, sources, turns, calls)
      after
        restore_pending(snapshot)
      end
    else
      false -> {:error, :extraction_job_limit}
      error -> error
    end
  end

  defp settled_sessions(sources) do
    now = DateTime.utc_now()
    ids = Map.keys(sources)

    unsettled =
      Repo.all(from s in Session, where: s.id in ^ids)
      |> Enum.reject(&Sessions.settled?(&1, now))
      |> Enum.map(& &1.id)
      |> Enum.sort()

    if unsettled == [], do: :ok, else: {:error, {:unsettled_fixture_sessions, unsettled}}
  end

  defp finish_sessions(
         {:continue_sessions, registry, first, skipped},
         _context,
         sources,
         turns,
         calls
       ) do
    ids = Map.keys(sources) -- Enum.map(skipped, & &1.id)

    ExtractionBackend.with_registry(registry, fn ->
      with {:ok, second} <- drain([], [], ids),
           :ok <- anchored(turns, calls, ids) do
        {:ok,
         %{
           backend_id: ExtractionBackend.id(),
           model_id: ExtractionBackend.model_id(),
           catalog_version: Catalog.version(),
           provenance: "synthetic_fixture",
           eligible: %{turns: length(turns), calls: length(calls), sessions: length(ids)},
           ineligible: ineligible(sources, turns, calls),
           completed_jobs: first + second,
           skipped_sessions: skipped,
           failed: 0,
           provider_calls: 0
         }}
      end
    end)
  end

  defp finish_sessions(error, _, _, _, _), do: error

  defp ineligible(sources, turns, calls) do
    ids = Map.keys(sources)

    total_turns =
      Repo.one(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.session_id in ^ids and m.turn_boundary,
          select: count(m.id)
      )

    total_calls =
      Repo.one(
        from t in ToolCall,
          join: m in Message,
          on: m.id == t.use_message_id,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.session_id in ^ids,
          select: count(t.id)
      )

    %{turns: total_turns - length(turns), calls: total_calls - length(calls)}
  end

  defp anchored(turns, calls, sessions) do
    checks = [
      {LabeledTurn, TurnInsight, :turn_id, :turn_insight_id, Enum.map(turns, &elem(&1, 0))},
      {LabeledCall, CallInsight, :tool_call_id, :call_insight_id, Enum.map(calls, &elem(&1, 0))},
      {LabeledSession, SessionInsight, :session_id, :session_insight_id, sessions}
    ]

    valid = Enum.all?(checks, &anchor_matches?/1)
    if valid, do: :ok, else: {:error, :fixture_anchor_mismatch}
  end

  defp anchor_matches?({anchor, insight, target, foreign, ids}) do
    backend = ExtractionBackend.id()
    model = ExtractionBackend.model_id()

    count =
      Repo.one(
        from a in anchor,
          join: i in ^insight,
          on: i.id == field(a, ^foreign),
          where: field(a, ^target) in ^ids and i.backend_id == ^backend and i.model_id == ^model,
          select: count(a.id)
      )

    count == length(ids)
  end

  defp options(opts) do
    case Keyword.validate(opts, [:max_jobs]) do
      {:ok, validated} ->
        if is_integer(Keyword.get(validated, :max_jobs, 10_000)) and
             Keyword.get(validated, :max_jobs, 10_000) > 0,
           do: :ok,
           else: {:error, :invalid_extraction_options}

      _ ->
        {:error, :invalid_extraction_options}
    end
  end

  defp sources(context, %{dataset_id: dataset, session_ids: ids, request_ids: request_ids})
       when dataset == context.dataset_id do
    catalog =
      Catalog.sessions(
        anchor: context.anchored_at,
        days: context.specification["days"] || 14,
        cycles: context.specification["cycles"] || 2
      )

    authored = catalog |> Enum.flat_map(&authored_requests(&1, context.dataset_id)) |> Map.new()
    sessions = Repo.all(from s in Session, where: s.id in ^ids)
    rows = Repo.all(from r in RequestRecord, where: r.id in ^request_ids)
    session_keys = Map.new(sessions, &{&1.id, &1.asserted_key})

    valid =
      length(sessions) == length(ids) and length(rows) == length(request_ids) and
        Enum.all?(rows, &source_matches?(&1, authored, session_keys))

    if valid do
      grouped = Enum.group_by(rows, & &1.derived_session_id)

      {:ok,
       Map.new(sessions, fn session ->
         owned = Map.new(grouped[session.id] || [], &{&1.id, authored[&1.id]})
         {session.id, %{request_sources: owned}}
       end)}
    else
      {:error, :foreign_extraction_source}
    end
  end

  defp sources(_, _), do: {:error, :foreign_extraction_source}

  defp authored_requests(story, dataset_id) do
    ids =
      Enum.map(0..(2 * length(story.turns) - 1), fn ordinal ->
        Replay.stable_id(dataset_id, "#{story.id}:request:#{ordinal}")
      end)

    ids =
      if story.outcome == :retry,
        do: [Replay.stable_id(dataset_id, story.id <> ":retry") | ids],
        else: ids

    Enum.map(ids, &{&1, story})
  end

  defp source_matches?(row, authored, session_keys) do
    case Map.fetch(authored, row.id) do
      {:ok, story} -> session_keys[row.derived_session_id] == story.id
      :error -> false
    end
  end

  defp eligible(sources) do
    ids = Map.keys(sources)

    turns =
      Repo.all(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.session_id in ^ids and m.id in subquery(Eligibility.eligible_turns_query()),
          select: {m.id, a.session_id}
      )

    calls =
      Enum.flat_map(ids, fn id -> Enum.map(CallSelection.selected_calls(id), &{&1.id, id}) end)

    {:ok, turns, calls}
  end

  defp entries(turns, calls, sources) do
    Enum.reduce_while(
      Enum.map(turns, &{:turn, &1}) ++ Enum.map(calls, &{:call, &1}),
      {:ok, []},
      fn {kind, {id, session_id}}, {:ok, acc} ->
        with %{} = source <- request_source(kind, id, sources[session_id]),
             {:ok, entry} <- entry(kind, id, source) do
          {:cont, {:ok, [entry | acc]}}
        else
          nil -> {:halt, {:error, {:unknown_fixture_source, id}}}
          error -> {:halt, error}
        end
      end
    )
  end

  defp request_source(:turn, id, group) do
    request_id = Repo.one(from m in Message, where: m.id == ^id, select: m.first_request_id)
    group.request_sources[request_id]
  end

  defp request_source(:call, id, group) do
    request_id =
      Repo.one(
        from t in ToolCall,
          join: m in Message,
          on: m.id == t.use_message_id,
          where: t.id == ^id,
          select: m.first_request_id
      )

    group.request_sources[request_id]
  end

  defp entry(:turn, id, source) do
    with {:ok, messages} <- Digest.load_turn(id),
         true <- authored_user?(messages, source),
         true <- valid_messages?(messages, source) do
      candidates = messages |> Detectors.detect() |> Detectors.attach_tool_call_ids(id)

      digest = Digest.build(messages, candidates)

      {:ok,
       {:turn, digest,
        %{
          "summary" => "Fixture: " <> excerpt(digest, "user"),
          "activity" => "analyze",
          "domain" => "documents",
          "keywords" => ["demo-fixture"],
          "work_products" => [%{"kind" => "analysis", "title" => "Fictional work review"}]
        }}}
    else
      _ -> {:error, {:unknown_fixture_turn, id}}
    end
  end

  defp entry(:call, id, source) do
    with {:ok, call} <- Digest.load_call(id),
         true <-
           Enum.any?(
             source.turns,
             &(&1.tool_name == call.name and &1.tool_input == call.input and
                 &1.tool_result == call.result)
           ) do
      {:ok,
       {:call, Digest.build_call(call),
        %{
          "summary" => "Fixture tool interaction: " <> call.name
        }}}
    else
      _ -> {:error, {:unknown_fixture_call, id}}
    end
  end

  defp authored_user?(messages, source) do
    Enum.any?(source.turns, &user_present?(messages, &1.user))
  end

  defp user_present?(messages, user) do
    Enum.any?(messages, fn message ->
      message.role == "user" and
        Enum.any?(message.blocks, &(&1["type"] == "text" and &1["text"] == user))
    end)
  end

  defp valid_messages?(messages, source) do
    messages |> Enum.flat_map(& &1.blocks) |> Enum.all?(&authored_block?(&1, source.turns))
  end

  defp authored_block?(block, turns), do: Enum.any?(turns, &block_matches?(block, &1))

  defp block_matches?(%{"type" => "text", "text" => text}, turn),
    do: text in [turn.user, turn.assistant]

  defp block_matches?(%{"type" => "tool_use", "name" => name, "input" => input}, turn),
    do: name == turn.tool_name and input == turn.tool_input

  defp block_matches?(%{"type" => "tool_result", "content" => content}, turn),
    do: content in [turn.tool_result, [%{"type" => "text", "text" => turn.tool_result}]]

  defp block_matches?(_, _), do: false

  defp session_entries(sources) do
    Enum.reduce_while(sources, {:ok, [], []}, fn {id, _source}, {:ok, entries, skipped} ->
      case SessionDigest.load_session(id) do
        {:ok, loaded} ->
          digest = SessionDigest.build(loaded)

          label = %{
            "purpose" => "Fixture: " <> excerpt(digest, "opening"),
            "narrative" =>
              "Authored fictional work; no external action or provider evaluation is established.",
            "primary_activity" => "analyze",
            "primary_domain" => "documents",
            "archetype" => "focused_task",
            "outcome" => "partial",
            "keywords" => ["demo-fixture"]
          }

          {:cont, {:ok, [{:session, digest, label} | entries], skipped}}

        {:error, :not_labelable} ->
          {:cont, {:ok, entries, [%{id: id, reason: :no_labeled_turns} | skipped]}}

        error ->
          {:halt, error}
      end
    end)
  end

  # Authored wording uses only the bytes actually shown to the backend. Catalog
  # metadata (cycle, title, scripted outcome) may differ outside a bounded digest.
  # A repeated digest must therefore receive precisely the same fixture label.
  defp excerpt(digest, heading) do
    digest
    |> String.split("## " <> heading <> "\n", parts: 2)
    |> List.last()
    |> String.split("\n\n## ", parts: 2)
    |> hd()
    |> String.split()
    |> Enum.take(18)
    |> Enum.join(" ")
  end

  defp owned_jobs(turns, calls, sessions) do
    allowed =
      MapSet.new(
        Enum.map(turns, &{"turn_id", elem(&1, 0)}) ++
          Enum.map(calls, &{"tool_call_id", elem(&1, 0)}) ++
          Enum.map(sessions, &{"session_id", &1})
      )

    pending = pending()

    cond do
      Enum.any?(pending, &(&1.state == "executing")) ->
        {:error, :extract_jobs_executing}

      Enum.any?(pending, fn j ->
        j.worker != @worker or
            not Enum.any?(allowed, fn {key, id} -> j.args[key] == id end)
      end) ->
        {:error, :foreign_extract_jobs}

      true ->
        :ok
    end
  end

  defp restore_pending(snapshot) do
    Enum.each(snapshot, fn job ->
      Repo.update_all(
        from(j in Oban.Job,
          where: j.id == ^job.id and j.state in ^@pending and j.state != "executing"
        ),
        set: [state: job.state, scheduled_at: job.scheduled_at]
      )
    end)
  end

  defp pending,
    do: Repo.all(from j in Oban.Job, where: j.queue == "extract" and j.state in ^@pending)

  defp matches_args?(job, args), do: Enum.any?(args, &contains_args?(job, &1))
  defp contains_args?(job, arg), do: Enum.all?(arg, fn {key, value} -> job.args[key] == value end)

  defp drain(turns, calls, sessions) do
    args =
      Enum.map(turns, &%{"turn_id" => elem(&1, 0)}) ++
        Enum.map(calls, &%{"tool_call_id" => elem(&1, 0)}) ++
        Enum.map(sessions, &%{"session_id" => &1})

    Extract.enqueue_all(args)

    selected = Enum.filter(pending(), &matches_args?(&1, args))

    selected_ids = Enum.map(selected, & &1.id)
    # Session jobs wait until their summaries' input labels are committed.
    Repo.update_all(from(j in Oban.Job, where: j.queue == "extract" and j.state in ^@pending),
      set: [state: "scheduled", scheduled_at: DateTime.add(DateTime.utc_now(), 86_400)]
    )

    Repo.update_all(from(j in Oban.Job, where: j.id in ^selected_ids),
      set: [state: "available", scheduled_at: DateTime.utc_now()]
    )

    if selected_ids == [] do
      {:ok, 0}
    else
      result =
        Oban.drain_queue(
          queue: :extract,
          with_limit: length(selected_ids),
          with_recursion: false,
          with_scheduled: false,
          with_safety: false
        )

      if result.success == length(selected_ids),
        do: {:ok, result.success},
        else: {:error, {:extraction_incomplete, result}}
    end
  end
end
