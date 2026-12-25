defmodule Ixway.Gateway.Unreachable do
  @moduledoc """
  Which error to answer when no candidate backend ever reached the wire.

  The cases differ in *whose* problem it is, and the client acts on the
  difference: an absent capability is a 404 ("absent beats wrong" — pick
  another model), a credential the operator never configured is a 500, and
  anything genuinely exhausted is a 529. Answering 404 for a missing
  credential is a lie the client acts on — Claude Code renders it as "that
  model may not exist or you may not have access", which sends the operator
  hunting through `/model` when no model would have worked.

  The order of the `cond` below is the whole design. Each branch is placed so
  that the most actionable and most self-healing fact wins, and every message
  the client sees stays vague about configuration while the operator's copy
  goes to the log.
  """

  require Logger

  @typedoc "One candidate's outcome, as `attempt_candidates/4` records it."
  @type attempt :: %{required(:outcome) => term(), optional(:target) => map()}

  @doc "The `{kind, message}` to answer with, given every attempt that was made."
  @spec error(attempts :: [attempt()]) :: {atom(), String.t()}
  def error(attempts) do
    flags = flags(attempts)

    cond do
      # Named ahead of a credential fault on a lower-priority fallback: a
      # candidate that could have served and was momentarily unavailable is
      # both the more actionable fact and the self-healing one. Reported the
      # other way round, a Codex account between quota refreshes reads as a
      # credential to reissue.
      flags.capacity ->
        {:overloaded_error, capacity_detail(flags.capacity, flags.misconfigured?)}

      flags.misconfigured? ->
        Logger.warning("ixway: request unserved — " <> misconfiguration_detail(attempts))
        {:api_error, "backend credentials are not configured"}

      # Like `pool_saturated?` below: nothing was tried and failed here, so
      # reporting overload sends the operator looking for capacity they have.
      flags.build_failed? ->
        Logger.warning("ixway: request unserved — " <> build_failure_detail(attempts))
        {:api_error, "backend request could not be built"}

      # "Our own connection pool is full" is the actionable operator signal,
      # and it must never read as backend failure.
      flags.pool_saturated? ->
        {:overloaded_error, "gateway upstream connection pool at capacity"}

      flags.all_skipped? ->
        skipped_error(flags)

      true ->
        {:overloaded_error, "all candidate backends failed"}
    end
  end

  @doc "True when this outcome means the candidate was passed over, not tried."
  @spec skipped?(outcome :: term()) :: boolean()
  def skipped?({:diverted, _depth, _limit}), do: true
  def skipped?({:diverted_slo, _predicted, _slo}), do: true
  def skipped?({:diverted_model, _depth, _limit}), do: true
  def skipped?({:incapable, _capability}), do: true
  def skipped?(:no_count_tokens_support), do: true
  def skipped?({:skipped, _reason}), do: true
  def skipped?(_outcome), do: false

  defp skipped_error(%{completions_passthrough_only?: true}),
    do:
      {:not_found_error,
       "legacy /v1/completions is passthrough-only — no OpenAI-dialect backend serves this model"}

  defp skipped_error(%{embeddings_passthrough_only?: true}),
    do:
      {:not_found_error,
       "/v1/embeddings is passthrough-only — no OpenAI Chat-dialect backend at its default " <>
         "path serves this model"}

  defp skipped_error(%{gemini_passthrough_only?: true}),
    do:
      {:not_found_error,
       "this Gemini request (countTokens, a stream without alt=sse, or cachedContent) is " <>
         "passthrough-only — no Gemini API backend serves this model"}

  defp skipped_error(%{access_programs_require_responses?: true}),
    do: {:not_found_error, "access_programs requires a native Responses backend for this model"}

  # OpenAI lets a reference leave its type out, so a caller can send one, or a
  # malformed message, without having written the word the refusal uses.
  @untyped_reference ". An input item with an id and no type or role is read as an item_reference"

  # Codex alone keeps its own answer: the pool's documented contract, and the
  # status Codex clients already handle. Once any other candidate was skipped
  # for the same reason, the general limit is the honest one.
  defp skipped_error(%{
         codex_requires_full_history?: true,
         stored_state_requires_responses?: false
       }),
       do:
         {:invalid_request_error,
          "Managed Codex pools require full conversation input; previous_response_id, " <>
            "conversation and item_reference are not supported" <> @untyped_reference}

  defp skipped_error(%{codex_requires_full_history?: true}), do: stored_state_error()
  defp skipped_error(%{stored_state_requires_responses?: true}), do: stored_state_error()

  defp skipped_error(_flags), do: {:not_found_error, "no capable backend for this request"}

  defp stored_state_error,
    do:
      {:not_found_error,
       "previous_response_id, conversation and item_reference continue context the provider " <>
         "stored, and no native Responses backend serves this model; send the full history " <>
         "in input" <> @untyped_reference}

  # A skip reason that names the route's own limit, and the flag that makes
  # the refusal say so.
  @skip_flags %{
    completions_passthrough_only: :completions_passthrough_only?,
    embeddings_passthrough_only: :embeddings_passthrough_only?,
    gemini_passthrough_only: :gemini_passthrough_only?,
    access_programs_require_responses: :access_programs_require_responses?,
    stored_state_requires_responses: :stored_state_requires_responses?,
    codex_requires_full_history: :codex_requires_full_history?
  }

  defp flags(attempts) do
    initial =
      Map.merge(Map.new(Map.values(@skip_flags), &{&1, false}), %{
        misconfigured?: false,
        pool_saturated?: false,
        all_skipped?: true,
        build_failed?: false,
        capacity: nil
      })

    Enum.reduce(attempts, initial, fn %{outcome: outcome}, acc ->
      %{
        put_skip_flag(acc, outcome)
        | misconfigured?: acc.misconfigured? or misconfigured?(outcome),
          pool_saturated?: acc.pool_saturated? or match?({:pool_saturated, _}, outcome),
          all_skipped?: acc.all_skipped? and skipped?(outcome),
          build_failed?: acc.build_failed? or match?({:build_error, _}, outcome),
          # Attempts arrive in candidate order, so the first capacity
          # condition is the highest-priority backend that could have served.
          capacity: acc.capacity || capacity_reason(outcome)
      }
    end)
  end

  defp put_skip_flag(acc, {:skipped, reason}) do
    case @skip_flags do
      %{^reason => flag} -> Map.put(acc, flag, true)
      _other -> acc
    end
  end

  defp put_skip_flag(acc, _outcome), do: acc

  defp capacity_reason({:capacity, reason}), do: reason
  defp capacity_reason(_outcome), do: nil

  defp capacity_detail(reason, false), do: "no backend available: #{capacity_phrase(reason)}"

  defp capacity_detail(reason, true),
    do:
      "no backend available: #{capacity_phrase(reason)}; " <>
        "no other candidate has credentials configured"

  # The client reads this sentence, so the machine reason is written out in
  # words; the recorded attempt keeps the atom.
  defp capacity_phrase(:codex_account_unavailable),
    do: "no pooled Codex account could take this request"

  defp capacity_phrase(:subscription_unavailable),
    do:
      "the subscription backend is paused, out of quota, or its quota has not been read recently"

  defp capacity_phrase(:provider_overloaded), do: "the provider reported it is overloaded"
  defp capacity_phrase(:capacity), do: "every dispatch slot for this backend is busy"
  defp capacity_phrase(:queue_full), do: "the dispatch queue for this backend is full"
  defp capacity_phrase(:queue_timeout), do: "no dispatch slot freed up in time"

  defp capacity_phrase(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  defp capacity_phrase(_reason), do: "no dispatch slot is available"

  defp misconfiguration_detail(attempts) do
    attempts
    |> Enum.filter(&misconfigured?(&1.outcome))
    |> Enum.map_join("; ", fn %{outcome: {:skipped, {:missing_credential, backend, source}}} ->
      "backend #{backend} has no credential configured (#{inspect(source)})"
    end)
  end

  defp misconfigured?({:skipped, {:missing_credential, _backend, _source}}), do: true
  defp misconfigured?(_outcome), do: false

  defp build_failure_detail(attempts) do
    attempts
    |> Enum.filter(&match?({:build_error, _}, &1.outcome))
    |> Enum.map_join("; ", fn %{target: target, outcome: {:build_error, reason}} ->
      "backend #{target.backend} could not build a #{target.model} request " <>
        "(#{inspect(reason)})"
    end)
  end
end
