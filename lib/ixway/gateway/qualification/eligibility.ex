defmodule Ixway.Gateway.Qualification.Eligibility do
  @moduledoc "Hard, opt-in task eligibility before ranking and again before fulfillment."
  alias Ixway.Gateway.{Backend, Capability, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Contract, Identity, Work}

  @doc "Narrows the eligible targets before ranking when the request carries qualification evidence."
  @spec apply(decision :: map(), opts :: keyword()) :: map()
  def apply(decision, opts) do
    case Keyword.get(opts, :qualification) do
      nil -> decision
      request -> filter(decision, request)
    end
  end

  @doc "Collects the workflow and environment facts required for a qualified credential."
  @spec request(
          key :: map(),
          kind :: atom(),
          dialect :: atom(),
          body :: map(),
          facts :: map(),
          bytes :: non_neg_integer(),
          environment :: map()
        ) :: map() | nil
  def request(%{status: "qualified"} = key, kind, dialect, body, facts, bytes, environment) do
    %{
      key_id: key.id,
      project_id: key.project_id,
      body: body,
      facts: facts,
      dialect: dialect,
      input_bytes: bytes,
      model: body["model"],
      kind: kind,
      gateway_revision: environment.gateway_revision,
      trial_nonce: Map.get(environment, :trial_nonce),
      protocol_headers: environment.protocol_headers
    }
  end

  def request(_key, _kind, _dialect, _body, _facts, _bytes, _revision), do: nil

  @doc "Verifies the selected deployment against current qualification authority before dispatch."
  @spec recheck(context :: map(), backend :: map(), target :: map(), environment :: map()) ::
          :ok | {:error, atom()}
  def recheck(%{key: %{status: "qualified"}} = context, backend, target, revision) do
    request =
      request(
        context.key,
        context.kind,
        context.dialect_id,
        context.parsed,
        context.request_facts,
        byte_size(context.raw_body),
        revision
      )

    expected = context.decision.feature_values[:qualification]

    with {:ok, entry} <- Authority.lookup(context.key.id),
         nil <- request_reason(entry, request),
         nil <- target_reason(entry, request, backend, target),
         true <- forwarded_current?(entry, request, context),
         true <- expected && expected.grant_id == entry.grant.id do
      :ok
    else
      {:error, reason} -> {:error, reason}
      reason when is_atom(reason) and reason not in [nil, false] -> {:error, reason}
      _ -> {:error, :qualification_changed}
    end
  end

  def recheck(_context, _backend, _target, _revision), do: :ok

  defp forwarded_current?(entry, request, context) do
    treatments = entry.grant.payload["request_treatments"] || %{}
    expected = treatments[Contract.request_digest(request.body)]
    payload = entry.grant.payload

    (Map.has_key?(entry, :trial) or expected == context.qualification_forwarded_digest) and
      byte_size(context.forwarded_body) + request.facts.max_output_tokens +
        payload["template_reserve_tokens"] <= payload["context_tokens"]
  end

  defp filter(decision, request) do
    case Authority.lookup(request.key_id) do
      {:ok, entry} -> filter_entry(decision, request, entry)
      {:error, reason} -> exclude_all(decision, reason, %{state: :unknown, reason: reason})
    end
  end

  defp filter_entry(decision, request, entry) do
    metadata = %{
      state: :available,
      subject: entry.grant.payload["subject"],
      trial: Map.get(entry, :trial),
      grant_id: entry.grant.id,
      resource_generation: entry.resource.generation,
      cohort: entry.grant.payload["cohort"],
      assurance_basis: entry.grant.payload["assurance_basis"]
    }

    case request_reason(entry, request) do
      nil ->
        filter_targets(decision, request, entry, metadata)

      reason ->
        exclude_all(decision, reason, Map.merge(metadata, %{state: :unknown, reason: reason}))
    end
  end

  defp filter_targets(decision, request, entry, metadata) do
    {kept, excluded} =
      Enum.reduce(decision.candidates, {[], []}, fn target, {kept, excluded} ->
        reason =
          case Registry.dispatch_backend(target.backend) do
            {:ok, backend} -> target_reason(entry, request, backend, target)
            :error -> :deployment_unavailable
          end

        if reason,
          do: {kept, [%{target: target, reason: reason} | excluded]},
          else: {[target | kept], excluded}
      end)

    metadata =
      if kept == [] and excluded != [],
        do: Map.merge(metadata, %{state: :negative, reason: :no_qualified_target}),
        else: metadata

    %{
      decision
      | candidates: Enum.reverse(kept),
        excluded: decision.excluded ++ Enum.reverse(excluded),
        feature_values: Map.put(decision.feature_values, :qualification, metadata)
    }
  end

  defp request_reason(%{trial: trial} = entry, request) do
    cond do
      request.project_id != entry.grant.project_id ->
        :qualification_project_changed

      request.trial_nonce != trial.nonce ->
        :trial_step_not_granted

      request.model != entry.grant.payload["model"] ->
        :entrypoint_mismatch

      Contract.digest(request.protocol_headers) !=
          entry.grant.payload["protocol_headers_fingerprint"] ->
        :protocol_headers_changed

      Contract.request_digest(request.body) not in entry.grant.payload["request_digests"] ->
        :task_not_matched

      true ->
        Contract.resource_exclusion(entry.resource.payload, request) || resource_reason(entry)
    end
  end

  defp request_reason(entry, request) do
    cond do
      entry.grant.payload["version"] != 2 ->
        :qualification_contract_unavailable

      request.project_id != entry.grant.project_id ->
        :qualification_project_changed

      not match?(
        {:ok, _},
        Registry.intent_for(entry.grant.payload["entrypoint"], request.project_id)
      ) ->
        :qualification_profile_unavailable

      true ->
        Contract.request_exclusion(entry.grant.payload, request) ||
          Contract.resource_exclusion(entry.resource.payload, request) ||
          resource_reason(entry) || admission_reason()
    end
  end

  defp resource_reason(entry) do
    case Authority.resource(entry.resource.key) do
      {:ok, resource} when resource.generation == entry.resource.generation -> nil
      {:error, reason} -> reason
      _ -> :resource_identity_changed
    end
  end

  defp admission_reason do
    Contract.admission_exclusion(Authority.admission_contract())
  end

  defp target_reason(entry, request, backend, target) do
    target_scope_reason(entry, backend, target) ||
      target_identity_reason(entry, request, backend, target)
  end

  defp target_scope_reason(entry, backend, target) do
    payload = entry.grant.payload

    cond do
      target.backend != payload["backend"] or target.model != payload["model"] ->
        :target_not_granted

      Map.get(backend, :resource_authority) != :qualified_v1 ->
        :resource_contract_unavailable

      not Work.native_backend?(backend) ->
        :physical_protocol_unqualified

      not Backend.local?(backend) ->
        :qualification_local_only

      not account_supported?(backend) ->
        :account_domain_unqualified

      Backend.capacity_key(backend) != entry.resource.key ->
        :resource_identity_changed

      true ->
        nil
    end
  end

  defp account_supported?(backend),
    do:
      backend.auth == :none and backend.credentials == [] and
        is_nil(backend.codex_account_id) and is_nil(backend.subscription)

  defp target_identity_reason(entry, request, backend, target) do
    payload = entry.grant.payload

    cond do
      backend.dialect != request.dialect ->
        :physical_protocol_unqualified

      Identity.deployment(backend, target.model) != payload["deployment_fingerprint"] ->
        :deployment_identity_changed

      Identity.treatment(request.dialect, request.gateway_revision) !=
          payload["treatment_fingerprint"] ->
        :gateway_treatment_changed

      not capabilities_known?(backend, target, request.facts) ->
        :capability_unknown

      true ->
        nil
    end
  end

  defp capabilities_known?(backend, target, facts) do
    descriptor = Capability.describe(backend.id, target.model)

    descriptor.provenance in [:declared, :verified] and
      Enum.all?(facts.required_capabilities, &MapSet.member?(descriptor.capabilities, &1))
  end

  defp exclude_all(decision, reason, metadata) do
    excluded = Enum.map(decision.candidates, &%{target: &1, reason: reason})

    %{
      decision
      | candidates: [],
        excluded: decision.excluded ++ excluded,
        feature_values: Map.put(decision.feature_values, :qualification, metadata)
    }
  end
end
