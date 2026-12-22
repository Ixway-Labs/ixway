defmodule Ixway.Demo.Replay do
  @moduledoc """
  Replays fictional work through the normal observation pipeline.

  The catalog describes stories. This module builds Anthropic-shaped tool
  loops and emits them through `Ixway.Observe`, waits for storage, and drains
  only the owned derivation jobs. No gateway dispatch or provider call occurs.
  Token counts are deterministic fixture values, explicitly marked on every
  request's `capture_provenance`; they are not provider measurements.

  Fictional model names have no price rows. Ledger totals stay UNPRICED;
  this lane does not invent provider spend or verified savings. The fixture
  uses the ordinary usage decoder, protected-body hashing, chunk capture,
  sequence storage, thread accretion, attribution and waste calculations.

  A persisted safety context fixes the dataset and clock. Requests have
  deterministic ids, so rerunning resumes an interrupted import. A settled
  request missing storage is refused for inspection rather than silently
  counted as imported. Destructive resets belong to a separate operator flow.
  """

  import Ecto.Query

  alias Ixway.Demo.{Catalog, Safety, Seed}
  alias Ixway.Execution.Project
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, DeriveBatch, Envelope, RequestRecord, Session}
  alias Ixway.Repo

  @pending ~w(available scheduled retryable executing)

  @doc """
  Imports the finite catalog selected by an authorized, persisted context.

  `:timeout` bounds each pipeline flush. `:session_limit` permits a bounded
  partial import; rerunning without it resumes the same full dataset.
  """
  @spec run(context :: map(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def run(context, opts \\ []) do
    with :ok <- Safety.validate_context(context),
         {:ok, sessions} <- sessions(context, opts),
         {:ok, roster} <- Seed.run(context) do
      exchanges = Enum.flat_map(sessions, &envelopes(&1, roster.keys[&1.employee_id], context))
      request_ids = Enum.map(exchanges, & &1.request_ids.ours)
      existing = existing_ids(request_ids)
      assertions = Map.new(exchanges, &{&1.request_ids.ours, &1.session.id})

      with :ok <- replay(exchanges, existing, Keyword.get(opts, :timeout, 30_000)),
           :ok <- stored?(request_ids),
           {:ok, jobs} <- derive(request_ids),
           {:ok, report} <- report(request_ids, sessions, existing, jobs, assertions) do
        {:ok,
         Map.merge(report, %{
           dataset_id: context.dataset_id,
           anchored_at: context.anchored_at,
           employees: roster.employees,
           units: roster.units,
           provenance: "synthetic_fixture",
           provider_calls: 0
         })}
      end
    end
  end

  @doc "Builds reproducible buffered tool loops without reading the database."
  @spec envelopes(session :: map(), key :: struct(), context :: map()) :: [Envelope.t()]
  def envelopes(session, key, context) do
    model = "ixway-demo/" <> to_string(session.model_tier) <> "-v#{Catalog.version()}"

    {exchanges, _history, _ordinal} =
      session.turns
      |> Enum.with_index()
      |> Enum.reduce({[], [], 0}, fn {turn, index}, {exchanges, history, ordinal} ->
        history = history ++ [message("user", text(turn.user))]
        call_id = "demo_call_" <> stable_id(context.dataset_id, "#{session.id}:#{index}")

        call = %{
          "type" => "tool_use",
          "id" => call_id,
          "name" => turn.tool_name,
          "input" => turn.tool_input
        }

        request = request(model, session, history)
        call_response = response(model, request, [call], "tool_use")
        first = envelope(session, key, context, request, call_response, ordinal, :success)
        history = history ++ [message("assistant", [call])]

        result = %{
          "type" => "tool_result",
          "tool_use_id" => call_id,
          "content" => turn.tool_result
        }

        history = history ++ [message("user", [result])]
        request = request(model, session, history)
        content = text(turn.assistant)
        final_response = response(model, request, content, "end_turn")
        outcome = if index == length(session.turns) - 1, do: session.outcome, else: :success
        second = envelope(session, key, context, request, final_response, ordinal + 1, outcome)
        history = history ++ [message("assistant", content)]
        {exchanges ++ [first, second], history, ordinal + 2}
      end)

    if session.outcome == :retry do
      [first | _] = exchanges

      retry = %{
        first
        | request_ids: %{ours: stable_id(context.dataset_id, session.id <> ":retry")},
          requested_at: DateTime.add(first.requested_at, -1, :second),
          completed_at: DateTime.add(first.requested_at, -900, :millisecond),
          upstream_started_at: DateTime.add(first.requested_at, -990, :millisecond),
          first_byte_at: nil,
          status: :upstream_error,
          http_status: 429,
          error: %{"type" => "rate_limit_error", "message" => "Synthetic retry example"},
          response_body: error_body("rate_limit_error", "Synthetic retry example")
      }

      [retry | exchanges]
    else
      exchanges
    end
  end

  @doc "Stable RFC 4122-shaped UUID for a dataset-owned fixture identity."
  @spec stable_id(dataset_id :: String.t(), identity :: String.t()) :: Ecto.UUID.t()
  def stable_id(dataset_id, identity) do
    <<a::32, b::16, _version::4, c::12, _variant::2, d::14, e::48, _::binary>> =
      :crypto.hash(:sha256, dataset_id <> "\0" <> identity)

    Ecto.UUID.load!(<<a::32, b::16, 5::4, c::12, 2::2, d::14, e::48>>)
  end

  defp sessions(context, opts) do
    opts = Keyword.validate!(opts, [:session_limit, :session_ids, :timeout])
    timeout = Keyword.get(opts, :timeout, 30_000)

    unless is_integer(timeout) and timeout > 0,
      do: raise(ArgumentError, "timeout must be a positive integer")

    catalog =
      Catalog.sessions(
        anchor: context.anchored_at,
        days: context.specification["days"] || 14,
        cycles: context.specification["cycles"] || 2
      )

    {:ok, select_sessions(catalog, opts)}
  rescue
    error in ArgumentError -> {:error, {:invalid_specification, Exception.message(error)}}
  end

  defp select_sessions(catalog, opts) do
    case {opts[:session_limit], opts[:session_ids]} do
      {nil, nil} ->
        catalog

      {limit, nil} when is_integer(limit) and limit > 0 ->
        Enum.take(catalog, limit)

      {nil, ids} when is_list(ids) and ids != [] ->
        known = MapSet.new(catalog, & &1.id)

        unless length(ids) == MapSet.size(MapSet.new(ids)) and
                 Enum.all?(ids, &MapSet.member?(known, &1)),
               do: raise(ArgumentError, "session_ids must be distinct catalog session ids")

        Enum.filter(catalog, &(&1.id in ids))

      _ ->
        raise ArgumentError, "supply either a positive session_limit or distinct session_ids"
    end
  end

  defp request(model, session, history) do
    tools =
      session.turns
      |> Enum.map(& &1.tool_name)
      |> Enum.uniq()
      |> Enum.map(fn name ->
        %{
          "name" => name,
          "description" => "Fictional work tool; fixture output only.",
          "input_schema" => %{"type" => "object", "additionalProperties" => true}
        }
      end)

    %{
      "model" => model,
      "max_tokens" => 4096,
      "stream" => false,
      "system" => [
        %{
          "type" => "text",
          "text" =>
            "Synthetic Ixway demo. All people, work, usage and outcomes are fictional. " <>
              "Session: #{session.id}. Assist with #{session.title}."
        }
      ],
      "tools" => tools,
      "messages" => history
    }
  end

  defp response(model, request, content, reason) do
    %{
      "id" => "demo_response",
      "type" => "message",
      "role" => "assistant",
      "model" => model,
      "content" => content,
      "stop_reason" => reason,
      "stop_sequence" => nil,
      "usage" => %{
        "input_tokens" => fixture_tokens(request),
        "output_tokens" => fixture_tokens(content),
        "cache_read_input_tokens" => 0,
        "cache_creation_input_tokens" => 0
      }
    }
  end

  defp envelope(session, key, context, request, response, ordinal, outcome) do
    requested_at =
      session.started_at
      |> DateTime.add(ordinal * 5, :second)
      |> microsecond_clock()

    id = stable_id(context.dataset_id, "#{session.id}:request:#{ordinal}")

    struct!(Envelope,
      key: key,
      auth_mode: :virtual_key,
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      upstream_started_at: DateTime.add(requested_at, 10, :millisecond),
      first_byte_at: DateTime.add(requested_at, 100, :millisecond),
      completed_at: DateTime.add(requested_at, 800, :millisecond),
      status: status(outcome),
      http_status: if(outcome == :error, do: 503, else: 200),
      interrupted: outcome == :interrupted,
      stream: false,
      request_ids: %{ours: id},
      request_headers: [{"x-ixway-demo", "synthetic-fixture-v#{Catalog.version()}"}],
      response_headers: [{"x-ixway-demo", "synthetic-fixture-v#{Catalog.version()}"}],
      request_body: Jason.encode!(request),
      response_body: response_body(response, outcome),
      requested_model: request["model"],
      resolved_model: request["model"],
      backend_id: "ixway-demo-fixture",
      egress_path: :passthrough,
      client_retry_count: if(outcome == :retry, do: 1, else: 0),
      session: %{
        id: session.id,
        source: "client_header",
        asserted_user: session.asserted_user,
        asserted_user_source: "header",
        project_id: Project.default_id(),
        assertions: %{
          application_name: Catalog.namespace() <> ":application",
          environment: "synthetic-demo",
          workflow_name: session.scenario_id,
          workflow_version: "v#{Catalog.version()}",
          conversation_id: session.id
        },
        provenance: %{
          "demo" => %{
            "dataset_id" => context.dataset_id,
            "generator" => "ixway-demo-v#{Catalog.version()}",
            "kind" => "synthetic_fixture",
            "usage" => "illustrative_bytes_divided_by_four",
            "scenario_id" => session.scenario_id,
            "employee_id" => session.employee_id,
            "outcome" => to_string(session.outcome)
          }
        }
      }
    )
  end

  defp status(:error), do: :upstream_error
  defp status(:interrupted), do: :client_cancelled
  defp status(_), do: :ok

  defp response_body(_response, :error),
    do: error_body("overloaded_error", "Synthetic unavailable-provider example")

  defp response_body(response, :interrupted),
    do: response |> Map.delete("usage") |> Map.put("stop_reason", nil) |> Jason.encode!()

  defp response_body(response, _outcome), do: Jason.encode!(response)

  defp error_body(type, message),
    do: Jason.encode!(%{"type" => "error", "error" => %{"type" => type, "message" => message}})

  defp fixture_tokens(value), do: max(div(byte_size(Jason.encode!(value)) + 3, 4), 1)
  defp text(value), do: [%{"type" => "text", "text" => value}]
  defp message(role, content), do: %{"role" => role, "content" => content}

  # PostgreSQL's utc_datetime_usec round-trip keeps six fractional digits.
  # The ledger hashes ISO8601 clocks, so the fixture must supply that same
  # representation before settlement rather than relying on SQL to pad it.
  defp microsecond_clock(%DateTime{microsecond: {value, _precision}} = clock),
    do: %{clock | microsecond: {value, 6}}

  defp existing_ids(ids) do
    Repo.all(from r in RequestRecord, where: r.id in ^ids, select: r.id) |> MapSet.new()
  end

  defp replay(exchanges, existing, timeout) do
    exchanges
    |> Enum.reject(&MapSet.member?(existing, &1.request_ids.ours))
    |> Enum.chunk_every(16)
    |> Enum.each(fn batch ->
      Enum.each(batch, &Observe.emit/1)
      Observe.sync(timeout)
    end)
  end

  defp stored?(ids) do
    raw_ids = Enum.map(ids, &Ecto.UUID.dump!/1)

    complete =
      Repo.all(
        from r in "gateway_requests",
          as: :request,
          join: s in "block_sequences",
          on: s.gateway_request_id == r.id,
          where:
            r.id in ^raw_ids and
              exists(
                from c in "raw_captures",
                  where: c.gateway_request_id == parent_as(:request).id,
                  select: 1
              ),
          select: type(r.id, Ecto.UUID)
      )
      |> MapSet.new()

    missing = Enum.reject(ids, &MapSet.member?(complete, &1))
    if missing == [], do: :ok, else: {:error, {:incomplete_storage, missing}}
  end

  defp derive(ids) do
    pending =
      Repo.all(
        from j in Oban.Job,
          where: j.queue == "derive" and j.state in ^@pending,
          select: %{id: j.id, worker: j.worker, args: j.args, state: j.state}
      )

    owned = MapSet.new(ids)

    cond do
      Enum.any?(
        pending,
        fn job ->
          members = DeriveBatch.members(job)
          members == [] or Enum.any?(members, &(not MapSet.member?(owned, &1)))
        end
      ) ->
        {:error, :foreign_derive_jobs}

      Enum.any?(pending, &(&1.state == "executing")) ->
        {:error, :derive_jobs_executing}

      pending == [] ->
        {:ok, 0}

      true ->
        result =
          Oban.drain_queue(
            queue: :derive,
            with_limit: length(pending),
            with_scheduled: true,
            with_safety: false
          )

        if result.success == length(pending),
          do: {:ok, result.success},
          else: {:error, {:derive_incomplete, result}}
    end
  end

  defp report(ids, sessions, existing, jobs, assertions) do
    rows = Repo.all(from r in RequestRecord, where: r.id in ^ids)
    raw_ids = Enum.map(ids, &Ecto.UUID.dump!/1)

    findings =
      Repo.all(
        from r in "gateway_requests",
          where: r.id in ^raw_ids,
          select: {type(r.id, Ecto.UUID), {r.derive_version, r.cache_miss_class}}
      )
      |> Map.new()

    completed =
      Repo.all(
        from j in Oban.Job,
          where: j.queue == "derive" and j.state == "completed",
          select: %{worker: j.worker, args: j.args}
      )
      |> Enum.flat_map(&DeriveBatch.members/1)
      |> MapSet.new()

    expected = Derive.derive_version()

    incomplete =
      Enum.filter(rows, fn row ->
        is_nil(row.derived_session_id) or not MapSet.member?(completed, row.id) or
          not match?({^expected, class} when is_binary(class), findings[row.id])
      end)

    derived_ids = Enum.map(rows, & &1.derived_session_id)

    asserted =
      Repo.all(from s in Session, where: s.id in ^derived_ids, select: {s.id, s.asserted_key})
      |> Map.new()

    misplaced = Enum.filter(rows, &(asserted[&1.derived_session_id] != assertions[&1.id]))

    cond do
      incomplete != [] ->
        {:error, {:missing_derivation, Enum.map(incomplete, & &1.id)}}

      misplaced != [] ->
        {:error, {:unexpected_session_identity, Enum.map(misplaced, & &1.id)}}

      true ->
        {:ok,
         %{
           requests: length(ids),
           inserted: length(ids) - MapSet.size(existing),
           existing: MapSet.size(existing),
           sessions: length(sessions),
           session_ids: rows |> Enum.map(& &1.derived_session_id) |> Enum.uniq() |> Enum.sort(),
           request_ids: ids,
           derived_jobs: jobs,
           unpriced: Enum.count(rows, & &1.unpriced),
           cost_usd: nil
         }}
    end
  end
end
