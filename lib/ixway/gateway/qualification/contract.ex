defmodule Ixway.Gateway.Qualification.Contract do
  @moduledoc """
  Pure version-1 applicability checks for owner-approved, constrained workflows.

  These checks narrow a current authority projection. They cannot create one,
  approve evidence, renew a lease or grant a provider capability. Exact request
  membership deliberately supports a small frozen workflow before a learned
  matcher has independent qualification.
  """

  @max_request_bytes 65_536
  alias Ixway.Gateway.Qualification.Cohort
  @max_grant_bytes 65_536
  @dialects ["openai_chat", "anthropic"]
  @resource_controls ~w(model messages max_tokens stream temperature top_p seed tools tool_choice parallel_tool_calls stop presence_penalty frequency_penalty response_format)

  @doc "Refuse unknown physical-admission protocol versions, including future revisions."
  @spec admission_exclusion(version :: term()) :: nil | :resource_contract_unavailable
  def admission_exclusion(1), do: nil
  def admission_exclusion(_version), do: :resource_contract_unavailable

  @doc "Fingerprints cohort membership independently of the requested model alias."
  @spec request_digest(body :: map()) :: String.t() | {:error, atom()}
  def request_digest(body) do
    with {:ok, projected} <- Cohort.project(body), do: digest(Map.delete(projected, "model"))
  end

  @doc "Fingerprints the effective native request with the deployment's model name normalized."
  @spec forwarded_digest(body :: binary()) :: String.t() | {:error, atom()}
  def forwarded_digest(body) do
    with {:ok, %Jason.OrderedObject{values: pairs}} <- Cohort.forwarded_project(body) do
      # The actual native model is independently bound by deployment identity;
      # gateway alias spelling is replaced before it reaches the engine.
      projected = %Jason.OrderedObject{
        values:
          Enum.map(pairs, fn
            {"model", _alias} -> {"model", "<qualified-native-model>"}
            pair -> pair
          end)
      }

      digest(projected)
    end
  end

  @doc "Computes a lowercase SHA-256 digest of the deterministic Erlang term encoding."
  @spec digest(value :: term()) :: String.t()
  def digest(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @doc "Validate bounded grant data without interpreting an operator assertion as measured evidence."
  @spec validate(grant :: term()) :: :ok | {:error, atom()}
  def validate(%{"version" => 2, "evidence_ids" => ids} = grant) do
    if is_list(ids) and length(ids) == 2 and Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
      do: validate(Map.put(grant, "version", 1)),
      else: {:error, :invalid_grant}
  end

  def validate(%{} = grant) do
    with true <- :erlang.external_size(grant) <= @max_grant_bytes,
         1 <- grant["version"],
         true <- text?(grant["entrypoint"], 255),
         true <- text?(grant["cohort"], 255),
         "closed_tool_history_sha256_v1" <- grant["matcher"],
         hashes when is_list(hashes) and hashes != [] <- grant["request_digests"],
         true <- length(hashes) <= 128 and Enum.all?(hashes, &digest?/1),
         treatments when is_map(treatments) <- grant["request_treatments"],
         true <- Enum.sort(Map.keys(treatments)) == Enum.sort(Enum.uniq(hashes)),
         true <- Enum.all?(Map.values(treatments), &digest?/1),
         true <- digest?(grant["deployment_fingerprint"]),
         true <- digest?(grant["treatment_fingerprint"]),
         true <- digest?(grant["protocol_headers_fingerprint"]),
         dialects when is_list(dialects) and dialects != [] <- grant["dialects"],
         true <- Enum.all?(dialects, &(&1 in @dialects)),
         "local_only" <- grant["residency"],
         true <- integer?(grant["max_request_bytes"], 1, @max_request_bytes),
         true <- integer?(grant["max_output_tokens"], 1, 4_096),
         true <- integer?(grant["context_tokens"], 1, 262_144),
         true <- integer?(grant["template_reserve_tokens"], 1, 16_384),
         true <- text?(grant["resource_key"], 255),
         true <- text?(grant["backend"], 255),
         true <- text?(grant["model"], 255),
         "immutable_deployment" <- grant["assurance_basis"],
         true <- text?(grant["assurance_ref"], 512),
         true <- text?(grant["evidence_ref"], 255),
         "local_model" <- grant["subject"] do
      :ok
    else
      _ -> {:error, :invalid_grant}
    end
  end

  def validate(_grant), do: {:error, :invalid_grant}

  @doc "The shared physical envelope applies to ordinary work and trials as well as grants."
  @spec resource_exclusion(map(), map()) :: atom() | nil
  def resource_exclusion(envelope, request) do
    valid =
      Enum.all?([
        integer?(envelope["max_request_bytes"], 1, @max_request_bytes),
        integer?(envelope["max_output_tokens"], 1, 4_096),
        integer?(envelope["context_tokens"], 1, 262_144),
        integer?(envelope["template_reserve_tokens"], 1, 16_384),
        is_list(envelope["dialects"]) and envelope["dialects"] != []
      ])

    cond do
      not valid ->
        :physical_envelope_unknown

      not is_map(request.body) ->
        :request_facts_unknown

      request.kind != :chat ->
        :unqualified_protocol

      Atom.to_string(request.dialect) not in envelope["dialects"] ->
        :unqualified_protocol

      true ->
        resource_body_reason(request.body) || facts_reason(request.facts) ||
          envelope_reason(envelope, request)
    end
  end

  defp resource_body_reason(body) do
    cond do
      not single_generation?(body) -> :unqualified_generation_controls
      Enum.any?(Map.keys(body), &(&1 not in @resource_controls)) -> :physical_controls_unqualified
      not match?({:ok, _}, Cohort.project(body)) -> :physical_history_unqualified
      true -> nil
    end
  end

  @doc "Match the current request, including its controls and context reserve."
  @spec request_exclusion(grant :: map(), request :: map()) :: atom() | nil
  def request_exclusion(grant, request) do
    facts_reason(request.facts) || scope_reason(grant, request) ||
      envelope_reason(grant, request) || membership_reason(grant, request)
  end

  defp facts_reason(facts) do
    cond do
      facts.status != :complete -> :request_facts_unknown
      not stateless?(facts) -> :continuation_owner_required
      Enum.any?(facts.required_capabilities, &(&1 in [:vision, :audio])) -> :unqualified_media
      true -> nil
    end
  end

  defp scope_reason(grant, request) do
    cond do
      not single_generation?(request.body) ->
        :unqualified_generation_controls

      digest(Map.get(request, :protocol_headers, [])) != grant["protocol_headers_fingerprint"] ->
        :protocol_headers_changed

      request.kind != :chat ->
        :unqualified_protocol

      request.model != grant["entrypoint"] ->
        :entrypoint_mismatch

      Atom.to_string(request.dialect) not in grant["dialects"] ->
        :unqualified_protocol

      true ->
        nil
    end
  end

  defp envelope_reason(grant, request) do
    cond do
      request.input_bytes > grant["max_request_bytes"] ->
        :request_envelope

      not integer?(request.facts.max_output_tokens, 1, grant["max_output_tokens"]) ->
        :output_envelope

      not context_fits?(grant, request) ->
        :context_envelope

      not requested_context_fits?(grant, request.facts.context_limit) ->
        :context_envelope

      true ->
        nil
    end
  end

  defp membership_reason(grant, request) do
    case request_digest(request.body) do
      {:error, reason} -> reason
      hash -> if hash in grant["request_digests"], do: nil, else: :task_not_matched
    end
  end

  defp single_generation?(body) do
    Enum.all?(~w(n best_of num_return_sequences), &(Map.get(body, &1, 1) == 1)) and
      body["background"] != true and body["store"] != true and
      body["modalities"] in [nil, ["text"]] and not Map.has_key?(body, "generation_config")
  end

  defp requested_context_fits?(_grant, nil), do: true
  defp requested_context_fits?(grant, limit), do: integer?(limit, 1, grant["context_tokens"])

  @doc "Keep evidence availability typed; failed or unknown is never a negative label."
  @spec evidence(state :: atom(), generation :: term()) :: map()
  def evidence(state, generation)
      when state in [:available, :negative, :unknown, :stale, :failed],
      do: %{state: state, generation: generation}

  defp stateless?(facts),
    do: facts.state_references == %{} and not Map.get(facts, :nonportable_history, false)

  defp context_fits?(grant, request) do
    request.input_bytes + request.facts.max_output_tokens + grant["template_reserve_tokens"] <=
      grant["context_tokens"]
  end

  defp text?(value, max), do: is_binary(value) and byte_size(value) in 1..max
  defp integer?(value, min, max), do: is_integer(value) and value >= min and value <= max

  defp digest?(value),
    do: is_binary(value) and byte_size(value) == 64 and value =~ ~r/\A[0-9a-f]+\z/
end
