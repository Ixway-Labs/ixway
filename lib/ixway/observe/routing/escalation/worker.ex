defmodule Ixway.Observe.Routing.Escalation.Worker do
  @moduledoc """
  Once-per-answer judge work, scheduled off-path from durable derivation. A durable
  claim prevents duplicate jobs from duplicating spend; abandoned pending
  claims stay visible. Only decisions carrying the current live generation
  can publish a latch. Offline evaluations never publish one.
  """
  use Oban.Worker,
    queue: :route_advisory,
    max_attempts: 1,
    unique: [period: :infinity, fields: [:args], states: :incomplete]

  import Ecto.Query
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.Routing.Classifier.Document
  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Escalation.{Answer, Client, Judgment, State, Verdict}
  alias Ixway.Repo

  @verdicts Verdict.values()

  @doc "Schedules answer judgments for eligible sessions and returns the number queued."
  @spec maybe_schedule(map()) :: 0 | 1
  def maybe_schedule(%{session_source: source, routing_decision: %{"intent" => name}} = request)
      when source in ["metadata", "client_header"] do
    with false <- ixway_request?(Map.get(request, :request_class)),
         {:ok, intent} <- Registry.intent(name),
         {Escalation, opts} <- intent.strategy,
         :deferred <- Keyword.get(opts, :call, :off),
         generation when is_binary(generation) <-
           get_in(request.routing_decision, ["strategy", "replay", "feature_values", "generation"]) do
      %{request_id: request.id, intent: name, generation: generation} |> new() |> Oban.insert!()
      1
    else
      _ -> 0
    end
  end

  def maybe_schedule(_request), do: 0

  defp ixway_request?("ixway_" <> _rest), do: true
  defp ixway_request?(_other), do: false

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"request_id" => id, "intent" => name, "generation" => generation}
      }) do
    evaluate(id, name, source: "live", generation: generation)
    :ok
  end

  @doc "Evaluates one recorded answer; offline by default, without changing live state."
  @spec evaluate(Ecto.UUID.t(), String.t(), keyword()) ::
          {:ok, Judgment.t()} | {:error, term()} | :already_claimed
  def evaluate(id, name, options \\ []) do
    source = Keyword.get(options, :source, "offline")

    with true <- source in ["live", "offline"],
         {:ok, intent} <- Registry.intent(name),
         {Escalation, opts} <- intent.strategy,
         :deferred <- Keyword.get(opts, :call, :off),
         %RequestRecord{} = request <- Repo.get(RequestRecord, id),
         true <- request.session_source in ["metadata", "client_header"],
         generation = Escalation.revision(intent, opts, request.virtual_key_id),
         true <- is_nil(options[:generation]) or options[:generation] == generation,
         true <- source == "offline" or live_generation?(request, name, generation, options),
         {:ok, claim} <-
           claim(%{
             request_id: id,
             session_id: request.session_id,
             intent: name,
             generation: generation,
             source: source
           }) do
      judge_claim(claim, request, opts)
    else
      :already_claimed -> :already_claimed
      _ -> {:error, :inactive_or_changed_policy}
    end
  end

  defp live_generation?(request, name, generation, options) do
    decision = request.routing_decision || %{}

    decision["intent"] == name and generation == options[:generation] and
      get_in(decision, ["strategy", "replay", "feature_values", "generation"]) == generation
  end

  @doc false
  @spec claim(map()) :: {:ok, Judgment.t()} | :already_claimed
  def claim(attrs) do
    fields = [:request_id, :session_id, :intent, :generation, :source]
    row = struct(Judgment, Map.take(attrs, fields))

    case Repo.insert(row,
           on_conflict: :nothing,
           conflict_target: [:request_id, :intent, :generation, :source],
           returning: true
         ) do
      {:ok, %{inserted_at: nil}} ->
        :already_claimed

      {:ok, inserted} ->
        # Ecto may retain generated timestamps/id on a no-op insert. The
        # persisted identity, rather than those local fields, decides ownership.
        persisted =
          Repo.one(
            from j in Judgment,
              where:
                j.request_id == ^row.request_id and j.intent == ^row.intent and
                  j.generation == ^row.generation and j.source == ^row.source,
              select: j.id
          )

        if persisted == inserted.id, do: {:ok, inserted}, else: :already_claimed
    end
  end

  defp judge_claim(claim, request, opts) do
    with true <- efficient_response?(request, opts),
         {:ok, answer} <- Answer.project(request.id),
         {:ok, prompt} <- Document.fetch(opts[:prompt_file]) do
      started = System.monotonic_time(:millisecond)
      client = Keyword.get(opts, :client, Client)
      result = client.judge(answer, Keyword.put(opts, :prompt, prompt))
      elapsed = System.monotonic_time(:millisecond) - started

      complete(
        claim,
        result_attrs(result) |> Map.merge(%{latency_ms: elapsed, input_hash: answer.input_hash})
      )
    else
      false -> complete(claim, %{verdict: "excluded", reason: "not_efficient_response"})
      {:error, reason} -> complete(claim, %{verdict: "excluded", reason: reason_name(reason)})
      :error -> complete(claim, %{verdict: "excluded", reason: "prompt_unavailable"})
    end
  end

  defp efficient_response?(request, opts) do
    class = Keyword.get(opts, :efficient, :standard) |> to_string()
    states = (request.routing_decision || %{})["candidate_states"] || []

    Enum.any?(states, fn state ->
      state["backend"] == request.backend_id and state["model"] == request.resolved_model and
        state["capability_class"] == class
    end)
  end

  defp result_attrs({:ok, %{verdict: verdict} = result})
       when verdict in @verdicts,
       do: %{verdict: verdict, judge_request_id: result[:request_id]}

  defp result_attrs({:error, reason}),
    do: %{
      verdict: "error",
      reason: reason_name(reason),
      judge_request_id: error_request_id(reason)
    }

  defp result_attrs(_malformed), do: %{verdict: "error", reason: "invalid_client_result"}

  defp error_request_id(%{request_id: id}), do: id
  defp error_request_id({:status, _status, id}), do: id
  defp error_request_id(_reason), do: nil
  defp reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_name(%{reason: reason}), do: reason_name(reason)
  defp reason_name({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)
  defp reason_name({:status, _status, _id}), do: "status"
  defp reason_name(_reason), do: "judge_error"

  defp complete(claim, attrs) do
    now = DateTime.utc_now()
    changes = Map.merge(attrs, %{judged_at: now, updated_at: now})

    {1, _} =
      Repo.update_all(from(j in Judgment, where: j.id == ^claim.id and j.verdict == "pending"),
        set: Map.to_list(changes)
      )

    row = Repo.get!(Judgment, claim.id)

    if row.source == "live" and row.verdict == "escalate" do
      # Publish only this committed latch. Boot and periodic sweeps remain the
      # repair path for a node that misses the event.
      State.publish(row)
    end

    {:ok, row}
  end
end
