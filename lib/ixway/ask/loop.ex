defmodule Ixway.Ask.Loop do
  @moduledoc """
  Ask's host policy for a headless Lemieux session (ADR-0108).

  Lemieux owns the model/tool loop, transcript, task lifecycle and request
  limits. Ixway supplies scoped query tools, grounding/repair hooks, existing
  UI events and the audit row. No second model loop or wire decoder lives here.

  ## Page context (ADR-0141)

  `page_context:` — a payload `IxwayWeb.AskContext` derived from the page
  the asker is on — enters the conversation as its first tool result: the
  `prepare_next_turn` hook places one `page_context` call and its result
  right after the question on every request the tool phase sends, so each
  request carries the same prefix. It is added to the request, never to the
  transcript, so it is neither a citation nor grounding and costs nothing
  the ceiling counts; `page_context` is also a real read-only tool, so the
  history names a tool the request offers. The single-query rung offers no
  tools and is sent none of it. The audit row records it under
  `tool_calls["page_context"]`.

  ## Grounding

  An answer stands on data (a successful data tool), on the configuration
  guide (a successful `read_docs` of a section), or on both, and the
  outcome says which as `grounding`. A docs-only answer is `answered`: the
  guide is a source the answer can cite as `docs:<id>`. A docs search that
  read no section grounds nothing, as `describe_schema` grounds nothing.
  Docs reads have their own cap of four per question and never spend the
  data budget. The audit row records the grounding and, when the guide was
  read, `Ixway.Docs.version/0`.

  ## Live settings, and Ask for Configure alone

  `configure_areas:` — the Configure areas the asker may open, resolved by
  the web layer — offers `get_settings` and, with Routing, also
  `get_routing_policy` (`Ixway.AskConfiguration`). Their reads share a cap
  of six per question, apart from the data budget, and ground an answer as
  data: a setting's value is this installation's.

  `toolset: :configure` is Ask for a reader whose dashboard is Configure
  alone: the question is offered the guide and the settings
  tools and nothing else, runs in `tools` mode whatever `ask.mode` says
  (the single-query rung is a data query), and a call to any tool it was
  not offered is refused here as well as never offered.
  """
  alias Ixway.Agents
  alias Ixway.Agents.Provider
  alias Ixway.Ask.Client.Gateway
  alias Ixway.Ask.{EvidenceAnswer, Prompt, SingleQuery, Tool, Tools}
  alias Ixway.AskConfiguration
  alias Ixway.AskQuestions
  alias Ixway.Docs
  alias Ixway.Intelligence.Connections
  alias Ixway.Pricing
  alias Ixway.Query.{Scope, Spec}
  alias Lemieux.{Entry, Session}

  @data_tools ~w(run_query get_session get_work_summary get_content)
  # This installation's settings and routing policy: they ground an answer
  # as data, but are bounded apart from the data budget.
  @settings_tools ~w(get_settings get_routing_policy setup_status)
  @max_settings_reads 6
  # Charts draw what a question already holds, so they spend neither the
  # data budget nor ground an answer — but they are bounded all the same.
  @max_charts 4
  @max_schema_reads 4
  # The guide is not data, so its reads are bounded apart from the data
  # budget, like schema reads.
  @max_docs_reads 4
  @context_call_id "ixway-page-context"
  # Reasoning shares the output allowance with tool arguments and visible text;
  # planning needs room to reach its first scoped read, before grounding exists.
  @output_tokens 8_192
  @synthesis_tokens 8_192
  @type event :: tuple()
  @type outcome :: map()

  @doc "Runs one question with native Lemieux providers, tools and hooks."
  @spec run(String.t(), keyword()) :: outcome()
  def run(question, opts) do
    started = System.monotonic_time(:millisecond)
    config = Keyword.fetch!(opts, :config)
    scope = opts |> Keyword.fetch!(:scope) |> Scope.refresh() |> Scope.bind_policy()
    page_context = Keyword.get(opts, :page_context)
    tool_opts = tool_opts(opts, config, scope)
    %{toolset: toolset, configure_areas: areas, content: content?} = Map.new(tool_opts)
    mode = if toolset == :configure, do: :tools, else: Map.get(config, :mode, :auto)

    initial = %{
      question_id: Keyword.get_lazy(opts, :question_id, &Ecto.UUID.generate/0),
      question: question,
      config: config,
      limits: config.limits,
      scope: scope,
      page_context: page_context,
      toolset: toolset,
      configure_areas: areas,
      offered: tool_opts |> Tools.definitions() |> Enum.map(& &1["name"]),
      user_id: Keyword.get(opts, :user_id),
      now: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0),
      emit: Keyword.get(opts, :emit, fn _ -> :ok end),
      mode: mode,
      phase: if(mode == :single_query, do: :single_query, else: :tools),
      stream_phase: if(mode == :single_query, do: :single_query, else: :tools),
      stream_iteration: 0,
      pending_stream_requests: :queue.new(),
      retried?: false,
      final?: false,
      final_reason: nil,
      synthesis?: false,
      synthesis_sent?: false,
      sq_attempts: 0,
      outcome: nil,
      stop_reason: nil,
      error: nil,
      answer: nil,
      iterations: 0,
      calls: [],
      results: %{},
      request_ids: [],
      model_id: Connections.model_id(config.model),
      data_calls: 0,
      schema_calls: 0,
      docs_calls: 0,
      settings_calls: 0,
      chart_calls: 0,
      entries: [],
      sq_replies: []
    }

    {:ok, host} = Agent.start_link(fn -> initial end)

    try do
      # Endpoint resolution belongs to the host's loopback composition root.
      # Keep the provider factory injectable, like the former client boundary.
      factory = Keyword.get(opts, :provider_factory, Gateway)

      provider =
        Keyword.get_lazy(opts, :provider, fn ->
          factory.provider(initial, &observe_response(host, &1))
        end)

      session_opts = [
        provider: provider,
        model: "openai:" <> Connections.model_id(config.model),
        system:
          Prompt.system(initial.limits, initial.now,
            content: content?,
            context: not is_nil(page_context),
            settings: areas != [],
            routing: AskConfiguration.routing?(areas),
            setup: AskConfiguration.setup?(areas),
            toolset: toolset
          ),
        tools: [],
        host_tools: Tool.for_question(host, tool_opts),
        params: [max_tokens: @output_tokens],
        max_turns: initial.limits.max_iterations,
        max_requests: initial.limits.max_iterations,
        tool_output_bytes: 65_536,
        hooks: [
          before_tool_call: &before_tool(host, &1, &2),
          prepare_next_turn: &prepare(host, &1, &2),
          stop: &stop_hook(host, &1, &2)
        ],
        emit: &event(host, &1),
        # Ask states its own retry policy rather than taking the seam's
        # (ADR-0119), because here the request budget is also the tool
        # budget: a question's `max_requests` is `max_iterations`, and a
        # retry spends one of them. Off by default — nobody is behind an
        # interactive question to wait out a backoff. A caller that turns it
        # on gets honest accounting either way: `prepare/3` counts a retry as
        # the attempt it is, not as a second iteration.
        provider_retry: Keyword.get(opts, :provider_retry, false),
        timeout_ms:
          Keyword.get(opts, :timeout_ms, :timer.minutes(5) * initial.limits.max_iterations)
      ]

      if initial.phase == :single_query, do: initial.emit.({:phase, :single_query})
      result = Agents.run(question, session_opts)
      if match?({:ok, _}, result), do: sync_tool_errors(host, elem(result, 1).entries)
      state = Agent.get(host, & &1)
      outcome = outcome(state, result, started)
      stopped = String.to_existing_atom(outcome.outcome)
      state.emit.({:stopped, stopped})
      if Keyword.get(opts, :record, true), do: record(outcome, state)
      outcome
    after
      Agent.stop(host)
    end
  end

  # What the question is offered: stored content only on the full toolset
  # with both consents on, the page context when it was asked from a page,
  # and the settings tools by the Configure areas the asker may open.
  defp tool_opts(opts, config, scope) do
    toolset = Keyword.get(opts, :toolset, :full)

    [
      content:
        toolset == :full and Map.get(config, :include_content, false) and
          scope.read_policy["ask.include_content"] and scope.read_policy["query.prose_visible"],
      context: not is_nil(Keyword.get(opts, :page_context)),
      configure_areas: Keyword.get(opts, :configure_areas, []),
      toolset: toolset
    ]
  end

  defp observe_response(host, metadata) do
    Agent.update(host, fn state ->
      %{
        state
        | request_ids:
            if(metadata.request_id,
              do: state.request_ids ++ [metadata.request_id],
              else: state.request_ids
            ),
          model_id: metadata.model
      }
    end)
  end

  # The native request hook is the policy seam; Lemieux decides when to invoke
  # it, executes tools, and supplies the complete transcript on each call.
  defp prepare(host, request, context) do
    state = Agent.get(host, & &1)
    cost = cost(request.entries, state)

    cond do
      not current_read?(state) ->
        refuse_access(host)

      synthesis_already_sent?(state, context) ->
        {:deny, "The bounded synthesis recovery has already been attempted."}

      state.final? and not state.synthesis? ->
        Agent.update(host, &%{&1 | outcome: state.final_reason, stop_reason: "tool_use"})
        {:deny, "Ask final answer already requested"}

      over_budget?(cost, state) ->
        Agent.update(host, &%{&1 | outcome: :budget_exceeded})
        {:deny, "Ask cost ceiling reached"}

      true ->
        final_reason = final_reason(state, context)
        final? = not is_nil(final_reason)

        Agent.update(host, fn current ->
          next_iteration = current.iterations + iteration(context)
          stream = %{phase: current.phase, iteration: next_iteration}

          %{
            current
            | iterations: next_iteration,
              final?: final?,
              final_reason: final_reason,
              synthesis_sent?: state.synthesis?,
              pending_stream_requests: :queue.in(stream, current.pending_stream_requests)
          }
        end)

        {:ok, prepare_request(request, %{state | final_reason: final_reason}, final?)}
    end
  end

  defp final_reason(%{phase: :tools} = state, context) do
    cond do
      state.data_calls >= state.limits.max_tool_calls -> :tool_call_limit
      grounded?(state) and final_request?(state, context) -> :iteration_limit
      true -> nil
    end
  end

  defp final_reason(_state, _context), do: nil

  defp final_request?(state, context) do
    info = Session.info(context.session)

    state.iterations >= state.limits.max_iterations - 1 or
      (is_integer(info.max_requests) and info.requests >= info.max_requests - 1)
  end

  defp synthesis_already_sent?(%{synthesis?: true, synthesis_sent?: true}, context),
    do: is_nil(Map.get(context, :retry))

  defp synthesis_already_sent?(_state, _context), do: false

  # A provider retry re-enters preparation with the same question, so current
  # host policy still applies to it — but it is a second attempt at one
  # iteration, not a second iteration. `iterations` is what the audit row
  # reports and what `outcome/3` compares against completed turns to decide
  # spend is unknown; the session's request budget is what counts attempts.
  defp iteration(%{retry: retry}) when not is_nil(retry), do: 0
  defp iteration(_context), do: 1

  defp prepare_request(request, %{synthesis?: true} = state, _final?) do
    params =
      request.params
      |> Keyword.delete(:tool_choice)
      |> Keyword.put(:max_tokens, @synthesis_tokens)

    with_context(
      %{
        request
        | tools: [],
          params: params,
          system: request.system <> "\n\n" <> Prompt.synthesis_recovery()
      },
      state
    )
  end

  defp prepare_request(request, %{phase: :single_query} = state, _final?) do
    # Keep only this phase's replies. Auto's ungrounded narrative is not input
    # to the query planner and never becomes an answer by surviving a fallback.
    entries = Enum.filter(request.entries, &(&1.type in [:user, :assistant]))
    entries = Enum.take(entries, -(1 + 2 * state.sq_attempts))

    %{
      request
      | system: Prompt.single_query(state.scope),
        entries: entries,
        tools: [],
        params: [max_tokens: @output_tokens]
    }
  end

  defp prepare_request(request, state, true),
    do:
      with_context(
        answer_allowance(
          %{
            request
            | tools: [],
              params: Keyword.delete(request.params, :tool_choice),
              system: request.system <> "\n\n" <> Prompt.final_answer(state.final_reason)
          },
          state
        ),
        state
      )

  defp prepare_request(request, state, false) do
    system =
      if state.data_calls == state.limits.max_tool_calls - 1,
        do: request.system <> "\n\n" <> Prompt.last_data_call(),
        else: request.system

    request =
      if state.retried? and state.calls == [],
        do: %{
          request
          | system: system <> "\n\n" <> Prompt.force_tools(state.toolset),
            params: Keyword.put(request.params, :tool_choice, :required)
        },
        else: %{request | system: system}

    with_context(answer_allowance(request, state), state)
  end

  defp answer_allowance(request, state) do
    tokens = if grounded?(state), do: @synthesis_tokens, else: @output_tokens
    %{request | params: Keyword.put(request.params, :max_tokens, tokens)}
  end

  # The page context as the conversation's first tool result: one call and
  # its answer, right after the question, on every tool-phase request — so
  # every request shares the prefix and the model reads it as data it
  # fetched, under the same policy as any other result. Placed in the
  # request, never appended to the transcript.
  defp with_context(request, %{page_context: nil}), do: request

  defp with_context(request, %{page_context: context}) do
    call =
      Entry.new(:assistant, %{
        "content" => [],
        "tool_calls" => [
          %{"id" => @context_call_id, "name" => "page_context", "arguments" => %{}}
        ]
      })

    result =
      Entry.new(:tool_result, %{
        "call_id" => @context_call_id,
        "name" => "page_context",
        "output" => Tools.encode(context),
        "error" => false
      })

    case Enum.split_while(request.entries, &(&1.type != :user)) do
      {before, [question | rest]} ->
        %{request | entries: before ++ [question, call, result | rest]}

      {_all, []} ->
        request
    end
  end

  defp before_tool(host, _call, context) do
    state = Agent.get(host, & &1)

    cond do
      not current_read?(state) ->
        refuse_access(host)

      state.synthesis? ->
        {:deny, "No additional tool reads are allowed during the bounded synthesis recovery."}

      over_budget?(cost(Session.snapshot(context.session).entries, state), state) ->
        Agent.update(host, &%{&1 | outcome: :budget_exceeded})
        {:deny, "Ask cost ceiling reached"}

      true ->
        :allow
    end
  end

  # A retained transcript is another disclosure on every request, including
  # retries. UI teardown and fresh tool reads cannot authorize that dispatch.
  defp current_read?(state) do
    Scope.current_read?(state.scope)
  end

  defp refuse_access(host) do
    Agent.update(host, fn state ->
      %{
        state
        | outcome: :refused,
          stop_reason: "access_changed",
          answer: "",
          calls: [],
          results: %{},
          page_context: nil
      }
    end)

    {:deny, "Your access changed. Start a new question."}
  end

  defp stop_hook(host, reason, context) do
    snapshot = Session.snapshot(context.session)
    sync_tool_errors(host, snapshot.entries)
    state = Agent.get(host, & &1)
    text = answer_text(snapshot)

    cond do
      reason == :length ->
        recover_length(host, state, text)

      reason not in [:stop, :end_turn] ->
        :allow

      state.phase == :single_query ->
        single_query(host, state, text)

      over_budget?(cost(snapshot.entries, state), state) ->
        finish(host, :budget_exceeded, text, reason)

      state.final? and work_evidence_missing?(state) ->
        finish(
          host,
          :ungrounded,
          "I could not retrieve scoped work evidence before the tool budget ended. Empty outputs do not establish that no work occurred.",
          reason
        )

      state.final? ->
        finish(host, state.final_reason, text, reason)

      true ->
        stop_tools(host, state, text, reason)
    end
  end

  defp recover_length(host, state, text) do
    if synthesis_recoverable?(state, text) do
      Agent.update(host, &%{&1 | synthesis?: true})
      {:deny, Prompt.synthesis_recovery()}
    else
      :allow
    end
  end

  defp synthesis_recoverable?(state, text),
    do:
      String.trim(text) == "" and not state.synthesis? and state.phase == :tools and
        grounded?(state) and not work_evidence_missing?(state)

  defp stop_tools(host, state, text, reason) do
    if work_evidence_missing?(state),
      do: stop_missing_work(host, state, reason),
      else: stop_grounded_tools(host, state, text, reason)
  end

  defp stop_missing_work(host, %{retried?: false}, _reason) do
    Agent.update(host, &%{&1 | retried?: true})

    {:deny,
     "Before answering this work question, call get_work_summary with the requested window. Aggregate counts and empty outputs cannot establish what was built or that nothing was built."}
  end

  defp stop_missing_work(host, _state, reason) do
    finish(
      host,
      :ungrounded,
      "I could not retrieve the scoped work evidence needed to answer this question. Aggregate activity or an empty outputs list cannot establish what was built.",
      reason
    )
  end

  defp stop_grounded_tools(host, state, text, reason) do
    cond do
      grounded?(state) and not emulated?(text) ->
        finish(host, :answered, text, reason)

      state.calls == [] and not state.retried? ->
        Agent.update(host, &%{&1 | retried?: true})
        {:deny, Prompt.force_tools(state.toolset)}

      state.mode == :auto ->
        Agent.update(host, &%{&1 | phase: :single_query, answer: nil})
        {:deny, state.question}

      true ->
        finish(
          host,
          :ungrounded,
          text,
          if(emulated?(text), do: "emulated_tool_call", else: "no_tool_use")
        )
    end
  end

  defp single_query(host, state, text) do
    Agent.update(host, &%{&1 | sq_replies: &1.sq_replies ++ [text]})

    case SingleQuery.parse_reply(text) do
      {:ok, _map, spec} ->
        spec_map = Spec.to_map(spec)

        case execute(host, "single_query", %{"query" => spec_map}) do
          {:ok, _payload, meta} ->
            finish(host, :answered, SingleQuery.answer(spec_map, meta.result), "single_query")

          {:error, message, _meta} ->
            repair(host, state, text, message)
        end

      {:invalid, problems, attempted} ->
        message = SingleQuery.problems_text(problems)

        record_tool(host, %{
          name: "single_query",
          args: %{"query" => attempted},
          ok: false,
          error: message
        })

        repair(host, state, text, message)
    end
  end

  defp repair(host, %{sq_attempts: 0}, _text, message) do
    Agent.update(host, &%{&1 | sq_attempts: 1})
    {:deny, Prompt.single_query_repair(message)}
  end

  defp repair(host, _state, _text, _message) do
    text = Agent.get(host, &Enum.join(&1.sq_replies, "\n\n"))
    finish(host, :ungrounded, text, "no_spec")
  end

  defp finish(host, outcome, text, reason) do
    Agent.update(host, &%{&1 | outcome: outcome, answer: text, stop_reason: to_string(reason)})
    :allow
  end

  @doc false
  @spec execute(pid(), String.t(), map(), String.t() | nil) :: tuple()
  def execute(host, name, args, call_id \\ nil) do
    # Reservation is atomic even if Lemieux schedules a parallel tool batch.
    {state, allowed?} =
      Agent.get_and_update(host, fn state ->
        {key, max} = budget(name, state)
        allowed? = state[key] < max
        {{state, allowed?}, if(allowed?, do: Map.update!(state, key, &(&1 + 1)), else: state)}
      end)

    actual = if name == "single_query", do: "run_query", else: name

    result =
      with true <- current_read?(state),
           :ok <- offered(state, actual),
           true <- allowed?,
           {:ok, tool, validated} <- Tools.validate(actual, args) do
        Tools.execute(tool, validated, %{
          scope: state.scope,
          row_cap: state.limits.result_row_cap,
          now: state.now,
          results: state.results,
          page_context: state.page_context,
          configure_areas: state.configure_areas
        })
      else
        false ->
          {:error, limit_message(name), %{name: name, args: args, ok: false}}

        {:not_offered, message} ->
          {:error, message, %{name: name, args: args, ok: false, error: message}}

        {:error, message} ->
          {:error, message, %{name: name, args: args, ok: false, error: message}}
      end

    meta = elem(result, 2) |> Map.put(:name, name) |> Map.put(:call_id, call_id)
    meta = if elem(result, 0) == :error, do: Map.put(meta, :error, elem(result, 1)), else: meta
    record_tool(host, meta)
    put_elem(result, 2, meta)
  end

  defp budget(name, _state) when name in ~w(describe_schema page_context),
    do: {:schema_calls, @max_schema_reads}

  defp budget("render_chart", _state), do: {:chart_calls, @max_charts}

  defp budget(name, _state) when name in @settings_tools,
    do: {:settings_calls, @max_settings_reads}

  defp budget("read_docs", _state), do: {:docs_calls, @max_docs_reads}
  defp budget(_data_tool, state), do: {:data_calls, state.limits.max_tool_calls}

  defp limit_message("render_chart"),
    do: "chart limit reached (#{@max_charts} per question); answer with what you have"

  defp limit_message("read_docs"),
    do: "docs read limit reached (#{@max_docs_reads} per question); answer with what you have"

  defp limit_message(name) when name in @settings_tools,
    do:
      "settings read limit reached (#{@max_settings_reads} per question); answer with what you have"

  defp limit_message(_name), do: "tool call limit reached; answer with what you have"

  # Only what this question was offered runs: a Configure-only question was
  # never given a data tool, and a name it was not given is refused here too.
  defp offered(state, name) do
    if name in state.offered,
      do: :ok,
      else: {:not_offered, "#{name} is not available to this question"}
  end

  defp record_tool(host, meta) do
    {emit, public} =
      Agent.get_and_update(host, fn state ->
        meta =
          Map.merge(
            %{
              index: length(state.calls) + 1,
              result_id: nil,
              row_count: nil,
              elapsed_ms: nil,
              spec: nil
            },
            meta
          )

        public = Map.drop(meta, [:result, :results])

        results =
          if meta[:result_id] && meta[:result],
            do: Map.put(state.results, meta.result_id, meta.result),
            else: state.results

        results = Map.merge(results, meta[:results] || %{})

        {{state.emit, public},
         %{
           state
           | calls: state.calls ++ [public],
             results: results
         }}
      end)

    emit.({:tool_call, Map.take(public, [:index, :name, :args])})
    emit.({:tool_result, public})
  end

  # Hooks run ahead of this subscriber. A request entry is emitted by the
  # session before its text, so delivery follows its admitted phase/iteration
  # rather than whichever policy state a later hook has already installed.
  defp event(host, {:entry, %{type: :request, payload: %{"kind" => "turn"}}}) do
    {emit, previous, stream} =
      Agent.get_and_update(host, fn state ->
        {{:value, stream}, pending} = :queue.out(state.pending_stream_requests)

        {{state.emit, state.stream_phase, stream},
         %{
           state
           | stream_phase: stream.phase,
             stream_iteration: stream.iteration,
             pending_stream_requests: pending
         }}
      end)

    if stream.phase == :single_query and previous != :single_query,
      do: emit.({:phase, :single_query})
  end

  defp event(host, {:text_delta, %{text: text}}) do
    state = Agent.get(host, & &1)
    if state.stream_phase == :tools, do: state.emit.({:text_delta, text})
  end

  defp event(host, {:entry, %{type: :assistant} = entry}) do
    state =
      Agent.get_and_update(host, fn state ->
        next = %{state | entries: state.entries ++ [entry]}
        {next, next}
      end)

    state.emit.({:turn, %{iteration: state.stream_iteration, cost: cost(state.entries, state)}})
  end

  defp event(host, {:error, reason}), do: Agent.update(host, &%{&1 | error: reason})
  defp event(_host, _event), do: :ok

  defp sync_tool_errors(host, entries) do
    calls =
      entries
      |> Enum.filter(&(&1.type == :assistant))
      |> Enum.flat_map(&(&1.payload["tool_calls"] || []))

    for entry <- entries, entry.type == :tool_result do
      id = entry.payload["call_id"]

      recorded = Agent.get(host, & &1.calls)

      unless Enum.any?(recorded, &(&1[:call_id] == id)) do
        call = Enum.find(calls, &(&1["id"] == id)) || %{}

        record_tool(host, %{
          name: entry.payload["name"],
          call_id: id,
          args: call["arguments"] || %{},
          ok: false,
          error: entry.payload["output"] || "tool refused"
        })
      end
    end
  end

  defp evidence_coverage(state),
    do: for(call <- state.calls, call.ok and call[:coverage], do: call.coverage)

  defp work_evidence_missing?(%{toolset: :configure}), do: false

  defp work_evidence_missing?(state),
    do: work_question?(state.question) and not work_coverage?(state)

  defp work_question?(question),
    do:
      Regex.match?(
        ~r/\b(?:what (?:did|have|has|was|were) (?:we|you|they|i|the team) (?:build|built|ship|shipped|accomplish|accomplished|do|done|finish|finished|deliver|delivered)|what (?:changed|was built|was shipped)|work summary|summari[sz]e (?:our|the team.s|my) work|what (?:are|were) (?:we|you|they|i) working on)\b/i,
        question
      )

  defp work_coverage?(state),
    do:
      Enum.any?(state.calls, &(&1.ok and &1.name == "get_work_summary" and is_map(&1[:coverage])))

  defp grounded?(state), do: not is_nil(grounding(state.calls))

  # What an answer stands on. A docs read grounds only when it returned a
  # section: an index hit is a pointer, not a source. The single-query rung's
  # executed spec is data.
  defp grounding(calls) do
    data? =
      Enum.any?(
        calls,
        &(&1.ok and &1.name in (["single_query" | @data_tools] ++ @settings_tools))
      )

    docs? =
      Enum.any?(calls, &(&1.ok and &1.name == "read_docs" and is_map_key(&1.args, "section")))

    case {data?, docs?} do
      {true, true} -> :both
      {true, false} -> :data
      {false, true} -> :docs
      {false, false} -> nil
    end
  end

  defp emulated?(text),
    do: Regex.match?(~r/^\s*\{(?=[^\n]*"name"\s*:)(?=[^\n]*"arguments"\s*:)/m, text)

  defp cost(entries, state) do
    entries
    |> Enum.filter(&(&1.type == :assistant))
    |> Enum.reduce(
      %{usd: Decimal.new(0), unpriced: false, input_tokens: 0, output_tokens: 0},
      fn entry, total ->
        usage = entry.usage || %{}
        normalized = Provider.usage_for_pricing(usage)

        usd = request_cost(usage, normalized, state)

        %{
          usd: Decimal.add(total.usd, usd || Decimal.new(0)),
          unpriced: total.unpriced or is_nil(usd),
          input_tokens: total.input_tokens + (Pricing.total_input(normalized) || 0),
          output_tokens: total.output_tokens + (usage["output_tokens"] || 0)
        }
      end
    )
  end

  defp request_cost(usage, normalized, state) do
    case Map.fetch(usage, "ixway_cost_usd") do
      {:ok, nil} ->
        nil

      {:ok, exact} ->
        Decimal.new(exact)

      :error ->
        priced = Pricing.cost(state.model_id, normalized, state.now, state.config.backend_id)
        if priced.unpriced, do: nil, else: priced.cost_usd
    end
  end

  defp over_budget?(%{unpriced: true}, _state), do: false

  defp over_budget?(cost, state),
    do: Decimal.compare(cost.usd, Decimal.from_float(state.limits.max_cost_usd)) != :lt

  defp outcome(state, {:ok, snapshot}, started) do
    state =
      if current_read?(state),
        do: state,
        else: %{
          state
          | outcome: :refused,
            stop_reason: "access_changed",
            answer: "",
            calls: [],
            results: %{},
            page_context: nil
        }

    reason = snapshot.reason
    outcome = state.outcome || reason_outcome(reason)
    {answer, answer_source} = completed_answer(state, snapshot, outcome)
    costing = cost(snapshot.entries, state)
    completed = Enum.count(snapshot.entries, &(&1.type == :assistant))
    costing = if state.iterations > completed, do: %{costing | unpriced: true}, else: costing

    %{
      question_id: state.question_id,
      question: state.question,
      answer: answer,
      answer_source: answer_source,
      synthesis_attempted: state.synthesis_sent?,
      mode: to_string(state.mode),
      outcome: to_string(outcome),
      stop_reason: state.stop_reason || failure_reason(state.error) || reason_text(reason),
      iterations: state.iterations,
      tool_calls: state.calls,
      results: state.results,
      grounding: if(outcome in [:ungrounded, :refused], do: nil, else: grounding(state.calls)),
      evidence_coverage: evidence_coverage(state),
      evidence_incomplete: work_evidence_missing?(state),
      cost: %{costing | usd: if(costing.unpriced, do: nil, else: costing.usd)},
      request_ids: Enum.uniq(state.request_ids),
      model_id: state.model_id,
      backend_id: state.config.backend_id,
      duration_ms: System.monotonic_time(:millisecond) - started,
      error: state.error,
      page_context: state.page_context,
      toolset: state.toolset
    }
  end

  defp outcome(state, {:error, reason}, started),
    do:
      outcome(
        %{state | outcome: state.outcome || :backend_error, error: reason},
        {:ok, %{entries: state.entries, reason: :error}},
        started
      )

  # Public text accompanying a successful chart is part of the answer, even
  # when the provider ends with a separate caveat. Earlier planning is not.
  defp assembled_answer(%{phase: :tools} = state, entries, outcome, final)
       when outcome not in [:refused, :cancelled, :ungrounded] do
    data_ids = successful_call_ids(state.calls, @data_tools ++ @settings_tools)
    chart_ids = successful_call_ids(state.calls, ["render_chart"])

    {_grounded, parts} =
      Enum.reduce(entries, {false, []}, &answer_part(&1, &2, data_ids, chart_ids))

    (parts ++ [final])
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.uniq()
    |> Enum.join("\n\n")
  end

  defp assembled_answer(_state, _entries, _outcome, final), do: final

  defp answer_part(%{type: :tool_result} = entry, {grounded, parts}, data_ids, _chart_ids),
    do: {grounded or entry.payload["call_id"] in data_ids, parts}

  defp answer_part(%{type: :assistant} = entry, {true, parts}, _data_ids, chart_ids) do
    chart? = Enum.any?(entry.payload["tool_calls"] || [], &(&1["id"] in chart_ids))
    text = Agents.text(%{entries: [entry]})
    if chart?, do: {true, parts ++ [text]}, else: {true, parts}
  end

  defp answer_part(_entry, accumulator, _data_ids, _chart_ids), do: accumulator

  defp successful_call_ids(calls, names),
    do: for(call <- calls, call.ok and call.name in names, do: call[:call_id])

  # Do not mistake the latest tool-call preface for a terminal reply when a
  # request limit interrupts the loop. The separate assembled_answer path
  # retains the existing successful-chart report text contract.
  defp answer_text(%{entries: entries}) do
    case entries |> Enum.filter(&(&1.type == :assistant)) |> List.last() do
      %{payload: %{"tool_calls" => calls}} when is_list(calls) and calls != [] -> ""
      nil -> ""
      entry -> Agents.text(%{entries: [entry]})
    end
  end

  defp completed_answer(state, snapshot, outcome) do
    text = state.answer || answer_text(snapshot)
    text = assembled_answer(state, snapshot.entries, outcome, text)

    if String.trim(text) == "" and outcome not in [:refused, :cancelled] do
      case EvidenceAnswer.render(state.results) do
        nil -> empty_answer(state, outcome, text)
        evidence -> {evidence, "held_evidence_fallback"}
      end
    else
      {text, "model"}
    end
  end

  defp empty_answer(state, outcome, _text)
       when outcome in [:max_tokens, :iteration_limit, :tool_call_limit, :budget_exceeded] do
    limit =
      case outcome do
        :max_tokens -> "output limit"
        :iteration_limit -> "iteration limit"
        :tool_call_limit -> "tool-call limit"
        :budget_exceeded -> "spending ceiling"
      end

    evidence =
      if grounded?(state),
        do:
          "Sources were retrieved, but no complete answer was produced. Inspect Ask Details for the available evidence.",
        else:
          "No data or documentation evidence was retrieved, so there is no grounded answer. Try a narrower question."

    {"Ask reached its #{limit}. #{evidence}", "limit_explanation"}
  end

  defp empty_answer(_state, _outcome, text), do: {text, "model"}

  defp reason_outcome(:max_turns), do: :iteration_limit
  defp reason_outcome({:budget, %{kind: :requests}}), do: :iteration_limit
  defp reason_outcome(:length), do: :max_tokens
  defp reason_outcome(:refusal), do: :refused
  defp reason_outcome(:stop), do: :ungrounded
  defp reason_outcome(:no_progress), do: :ungrounded
  defp reason_outcome(_), do: :backend_error
  # Keep a useful, bounded crash category without retaining a stack trace or
  # arbitrary provider payload in the audit row.
  defp failure_reason({:provider_crashed, {reason, _stack}}) when is_atom(reason),
    do: "provider_crashed:" <> Atom.to_string(reason)

  defp failure_reason({:provider_crashed, {%{__struct__: module}, _stack}}),
    do: "provider_crashed:" <> inspect(module)

  defp failure_reason(_), do: nil

  defp reason_text(:length), do: "max_tokens"
  defp reason_text(reason) when is_atom(reason), do: to_string(reason)
  defp reason_text(_), do: nil

  @doc "The audit-row attributes for an outcome — what `Ixway.AskQuestions.record/1` stores."
  @spec audit_attrs(outcome(), user_id :: term(), asked_at :: DateTime.t()) :: map()
  def audit_attrs(outcome, user_id, asked_at) do
    %{
      id: outcome.question_id,
      user_id: user_id,
      asked_at: asked_at,
      question: outcome.question,
      model_id: outcome.model_id,
      backend_id: outcome.backend_id,
      gateway_request_ids: outcome.request_ids,
      iterations: outcome.iterations,
      tool_calls:
        %{
          "mode" => outcome.mode,
          "calls" => Enum.map(outcome.tool_calls, &audit_tool_call/1),
          "answer_source" => Map.get(outcome, :answer_source, "model"),
          "synthesis_attempted" => Map.get(outcome, :synthesis_attempted, false)
        }
        |> put_context(Map.get(outcome, :page_context))
        |> put_toolset(Map.get(outcome, :toolset, :full))
        |> put_grounding(Map.get(outcome, :grounding))
        |> put_docs_version(outcome.tool_calls),
      answer_text: outcome.answer,
      outcome: outcome.outcome,
      stop_reason: outcome.stop_reason,
      input_tokens: outcome.cost.input_tokens,
      output_tokens: outcome.cost.output_tokens,
      cost_usd: outcome.cost.usd,
      unpriced: outcome.cost.unpriced,
      duration_ms: outcome.duration_ms
    }
  end

  # The context the question was asked with, as the structure the model
  # read — not free text — beside the calls it made.
  defp put_context(tool_calls, nil), do: tool_calls
  defp put_context(tool_calls, context), do: Map.put(tool_calls, "page_context", context)

  defp put_toolset(tool_calls, :full), do: tool_calls
  defp put_toolset(tool_calls, toolset), do: Map.put(tool_calls, "toolset", to_string(toolset))

  defp put_grounding(tool_calls, nil), do: tool_calls

  defp put_grounding(tool_calls, grounding),
    do: Map.put(tool_calls, "grounding", to_string(grounding))

  # Which guide the answer read: the pages change, and a cited section is
  # only checkable against the text it was read from.
  defp put_docs_version(tool_calls, calls) do
    if Enum.any?(calls, &(&1.name == "read_docs")),
      do: Map.put(tool_calls, "docs_version", Docs.version()),
      else: tool_calls
  end

  defp record(outcome, state) do
    case AskQuestions.record(audit_attrs(outcome, state.user_id, state.now)) do
      {:ok, _row} -> :ok
      {:error, changeset} -> raise "ask_questions row refused: #{inspect(changeset.errors)}"
    end
  end

  defp audit_tool_call(meta) do
    meta
    |> Map.take([
      :index,
      :name,
      :args,
      :ok,
      :row_count,
      :elapsed_ms,
      :result_id,
      :spec,
      :error,
      :coverage,
      :queries,
      :keys
    ])
    |> Enum.reject(&match?({:keys, nil}, &1))
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end
end
