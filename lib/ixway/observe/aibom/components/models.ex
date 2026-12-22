defmodule Ixway.Observe.AIBOM.Components.Models do
  @moduledoc "Dispatched model and service components with topology, performance and supplier evidence."

  import Ixway.Observe.AIBOM.Components.Evidence

  alias Ixway.Gateway.Backend
  alias Ixway.Observe.AIBOM.Components.Evidence
  alias Ixway.Observe.AIBOM.Sources

  @doc """
  One `:model` per dispatched `(resolved_model, backend)` and one `:service`
  per backend those rows name. `deployments` is
  `Ixway.Observe.AIBOM.Reads.deployments/1`'s map and `served`
  `Ixway.Observe.AIBOM.Reads.served/1`'s rows.
  """
  @spec models_and_services(
          [map()],
          %{optional({String.t(), String.t()}) => map()},
          [map()],
          [map()]
        ) :: Evidence.part()
  def models_and_services(rows, deployments, served, performance) do
    backends =
      rows |> Enum.map(& &1.backend) |> Enum.uniq() |> Map.new(&{&1, Sources.backend(&1)})

    served = Enum.group_by(served, &{&1.model, &1.backend})

    performance =
      Map.new(performance, fn row ->
        {if(row.model_level?, do: {row.model, row.backend}, else: row.backend), row}
      end)

    models =
      Enum.map(rows, fn row ->
        model(
          row,
          Map.fetch!(backends, row.backend),
          deployments,
          Map.get(served, {row.model, row.backend}, []),
          Map.get(performance, {row.model, row.backend})
        )
      end)

    services =
      rows
      |> Enum.group_by(& &1.backend)
      |> Enum.map(fn {backend_id, backend_rows} ->
        service(
          backend_id,
          Map.fetch!(backends, backend_id),
          backend_rows,
          Map.get(performance, backend_id)
        )
      end)

    merge([models ++ services])
  end

  defp model(row, backend, deployments, served, performance) do
    entry = Sources.catalogue(backend, row.model)
    local? = Sources.local?(backend)
    deployment = if local?, do: Map.get(deployments, {row.backend, row.model})
    operator = Sources.operator_facts(backend, row.model)
    requested = Enum.sort(row.requested)
    id = model_id(row.model, row.backend)
    reported = provider_reported(served)
    {version, version_source} = model_version(reported, operator, row.model)
    {producer, producer_source} = model_producer(entry, backend, local?, operator)
    purl = purl(local?, operator)
    supplier = model_supplier(backend)

    facts =
      %{
        name_source: observed("dispatched"),
        backend: observed(row.backend),
        requested_models: observed(requested),
        aliased: observed(Enum.any?(requested, &(&1 != row.model)))
      }
      |> Map.merge(Sources.catalogue_facts(entry))
      |> Map.merge(operator)
      |> Map.merge(deployment_facts(deployment))
      |> Map.merge(provider_facts(reported, served))
      |> Map.merge(performance_facts(performance))
      |> put_fact(:version_source, observed(version_source))
      |> put_fact(:hosting, hosting(backend))
      |> put_fact(:producer_source, inferred(producer_source))

    %{
      component: %{
        kind: :model,
        id: id,
        name: row.model,
        version: version,
        supplier: supplier,
        producer: producer,
        purl: purl,
        basis: :observed,
        confidence: nil,
        facts: facts,
        evidence: request_evidence(row, sessions: row.sessions)
      },
      relationships: [%{from: id, to: service_id(row.backend), type: :hosted_on}],
      unknowns:
        model_unknowns(id, entry, backend, deployment, served) ++
          model_identity_unknowns(id, backend, supplier, producer, purl) ++
          performance_unknowns(id, performance)
    }
  end

  # A self-hosted backend's logical provider names its engine's wire API
  # (`ollama`), which is software the operator runs, not a supplier.
  @doc "Returns the hosted service provider when the deployment has an external supplier."
  @spec model_supplier(backend :: Backend.t() | nil) :: Sources.fact() | nil
  def model_supplier(nil), do: nil

  def model_supplier(backend) do
    if Sources.self_hosted?(backend), do: nil, else: supplier(backend)
  end

  # The catalogue's producer first; for a local model without one, the owner
  # of the Hugging Face repository the operator's `source_ref` names.
  # Returns the producer and the rule that named it.
  defp model_producer(entry, backend, local?, operator) do
    case Sources.producer(entry, backend) do
      nil when local? ->
        case Sources.huggingface_owner(fact_value(operator, :profile_source_ref)) do
          nil -> {nil, nil}
          owner -> {%{value: owner, basis: :inferred}, "huggingface_repository_owner"}
        end

      nil ->
        {nil, nil}

      %{basis: :catalogue} = producer ->
        {producer, "catalogue_canonical_id"}

      producer ->
        {producer, "first_party_provider"}
    end
  end

  defp model_identity_unknowns(id, backend, supplier, producer, purl) do
    self_hosted? = Sources.self_hosted?(backend)

    [
      is_nil(supplier) and self_hosted? and self_hosted_supplier_unknown(id, backend),
      is_nil(backend) and
        unknown(
          id,
          :supplier,
          :needs_operator_declaration,
          "its backend is no longer in the gateway topology; only its ledger rows remain"
        ),
      is_nil(producer) and
        unknown(
          id,
          :producer,
          if(self_hosted?, do: :needs_operator_declaration, else: :not_in_catalogue),
          if(self_hosted?,
            do: "declare a Hugging Face source_ref in the model profile to name who published it",
            else: "the catalogue names no producer for this model"
          )
        ),
      is_nil(purl) and
        if(self_hosted?,
          do:
            unknown(
              id,
              :identifier,
              :needs_operator_declaration,
              "a package URL is derived only from a Hugging Face source_ref in the model profile"
            ),
          else:
            unknown(
              id,
              :identifier,
              :not_observable_from_proxy,
              "no package URL type exists for a hosted API model"
            )
        )
    ]
    |> Enum.filter(&is_map/1)
  end

  defp self_hosted_supplier_unknown(id, backend) do
    engine = Map.get(backend, :engine)

    unknown(
      id,
      :supplier,
      :needs_operator_declaration,
      "a self-hosted backend runs on infrastructure the operator chose; its engine (#{engine}) " <>
        "is software, not a supplier, and the bill holds no name for whoever operates it"
    )
  end

  ## Timings and outcomes

  # Upstream timings and outcomes, as `Reads.performance/1` reads them. A
  # timing no request carried is left out (and listed unknown), never zero.
  defp performance_facts(nil), do: %{}

  defp performance_facts(row) do
    counted = row.ok + row.failed

    %{
      upstream_first_byte_ms:
        timing(row.first_byte_p50, row.first_byte_p95, row.first_byte_requests),
      upstream_duration_ms: timing(row.duration_p50, row.duration_p95, row.duration_requests),
      request_outcomes:
        observed(%{
          "ok" => row.ok,
          "failed" => row.failed,
          "refused" => row.refused,
          "cancelled" => row.cancelled
        }),
      availability: if(counted > 0, do: observed(Float.round(row.ok / counted, 4)))
    }
    |> drop_nil()
  end

  defp timing(_p50, _p95, 0), do: nil

  defp timing(p50, p95, requests),
    do: observed(%{"p50" => p50, "p95" => p95, "requests" => requests})

  defp performance_unknowns(_id, nil), do: []

  defp performance_unknowns(id, row) do
    [
      row.first_byte_requests == 0 and row.duration_requests == 0 and
        unknown(
          id,
          :latency,
          :not_recorded_yet,
          "no request in the window recorded when the upstream call started and answered"
        ),
      row.ok + row.failed == 0 and
        unknown(
          id,
          :availability,
          :no_use_observed,
          "every request in the window was cancelled by the client or refused by policy"
        )
    ]
    |> Enum.filter(&is_map/1)
  end

  # The distinct ids providers reported for one dispatched model, with their
  # request counts, from settlement or the capture backfill (ADR-0295).
  defp provider_reported(served) do
    served
    |> Enum.filter(&(is_binary(&1.served_model) and &1.source in ["response", "capture"]))
    |> Enum.group_by(& &1.served_model, & &1.requests)
    |> Map.new(fn {model, counts} -> {model, Enum.sum(counts)} end)
  end

  # One provider-reported id in the window is the version, observed, unless
  # it merely echoes the dispatched name (a local engine answers with the tag
  # it was sent) and the operator declared a revision: an echo identifies
  # nothing, the revision does. Several ids are a fact, not a version. None
  # leaves the operator's declared revision. Never the dispatched name alone.
  defp model_version(reported, operator, dispatched) when map_size(reported) == 1 do
    [id] = Map.keys(reported)
    revision = fact_value(operator, :profile_revision)

    if id == dispatched and is_binary(revision),
      do: {revision, "operator_profile"},
      else: {id, "provider_reported"}
  end

  defp model_version(reported, _operator, _dispatched) when map_size(reported) > 1,
    do: {nil, nil}

  defp model_version(_reported, operator, _dispatched) do
    case fact_value(operator, :profile_revision) do
      nil -> {nil, nil}
      revision -> {revision, "operator_profile"}
    end
  end

  defp provider_facts(_reported, []), do: %{}

  defp provider_facts(reported, served) do
    %{
      provider_reported_models: if(reported != %{}, do: observed(reported)),
      provider_report_coverage: observed(coverage(served))
    }
    |> drop_nil()
  end

  # Requests by where their provider answer came from. `not_recorded` is a
  # row settled before the ledger kept the answer.
  defp coverage(served) do
    served
    |> Enum.group_by(&(&1.source || "not_recorded"), & &1.requests)
    |> Map.new(fn {source, counts} -> {source, Enum.sum(counts)} end)
  end

  @doc "The id of the `:model` component for a dispatched model on a backend."
  @spec model_id(model :: String.t(), backend :: String.t()) :: String.t()
  def model_id(model, backend), do: id("model", [backend, model])

  @doc "The id of the `:service` component for a backend."
  @spec service_id(backend :: String.t()) :: String.t()
  def service_id(backend), do: id("service", [backend])

  defp hosting(nil), do: nil
  defp hosting(backend), do: Map.get(Sources.service_facts(backend), :location)

  defp supplier(backend) do
    case Sources.service_facts(backend) do
      %{provider: provider} -> provider
      _none -> nil
    end
  end

  defp purl(true, operator),
    do:
      Sources.huggingface_purl(
        fact_value(operator, :profile_source_ref),
        fact_value(operator, :profile_revision)
      )

  defp purl(_hosted, _operator), do: nil

  defp deployment_facts(nil), do: %{}

  defp deployment_facts(%{facts: facts} = deployment) do
    detected = fn key -> get_in(facts || %{}, [key, "value"]) end

    %{
      deployment_artifact_digest: observed(detected.("artifact")),
      deployment_quantization: observed(detected.("quantization")),
      deployment_engine_version: observed(detected.("engine_version")),
      deployment_context_limit: observed(detected.("model_context_limit")),
      deployment_template_sha256: observed(detected.("template")),
      deployment_observed_at: observed(deployment.observed_at),
      deployment_reviewed: observed(deployment.reviewed?)
    }
    |> drop_nil()
  end

  defp model_unknowns(id, entry, backend, deployment, served) do
    local? = Sources.local?(backend)

    [
      provider_reported_unknown(id, coverage(served)),
      weights_unknown(id, local?, deployment),
      unknown(id, :licence, :needs_operator_declaration, "no licence is catalogued or declared"),
      unknown(id, :training_data, :not_observable_from_proxy, "training data is not on the wire"),
      unknown(
        id,
        :dataset_lineage,
        :not_observable_from_proxy,
        "dataset lineage is not on the wire"
      ),
      catalogue_unknown(id, entry)
    ]
    |> Enum.reject(&is_nil/1)
  end

  # Listed only when no request in the window carries a provider answer.
  # Rows that predate the record could still gain one from a capture;
  # translated or cached requests never will.
  defp provider_reported_unknown(id, coverage) do
    answered = Map.get(coverage, "response", 0) + Map.get(coverage, "capture", 0)
    not_recorded = Map.get(coverage, "not_recorded", 0)
    translated = Map.get(coverage, "translated", 0)

    cond do
      answered > 0 ->
        nil

      not_recorded > 0 ->
        unknown(
          id,
          :provider_reported_model,
          :not_recorded_yet,
          "#{count_phrase(not_recorded)} the ledger's record of the provider's answer" <>
            if(translated > 0,
              do: "; #{went_phrase(translated)} through translation, which cannot attest it",
              else: ""
            )
        )

      translated > 0 ->
        unknown(
          id,
          :provider_reported_model,
          :not_observable_from_proxy,
          "the translated path re-encodes the provider's answer, so it cannot attest which model answered"
        )

      true ->
        unknown(
          id,
          :provider_reported_model,
          :not_observable_from_proxy,
          "no response in the window named a model: " <>
            (coverage |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "#{k} #{v}" end))
        )
    end
  end

  defp count_phrase(1), do: "1 request predates"
  defp count_phrase(n), do: "#{n} requests predate"

  defp went_phrase(1), do: "1 request went"
  defp went_phrase(n), do: "#{n} requests went"

  defp catalogue_unknown(id, nil),
    do:
      unknown(
        id,
        :catalogue_entry,
        :not_in_catalogue,
        "the catalogue has no entry for this model on this provider"
      )

  defp catalogue_unknown(_id, _entry), do: nil

  defp weights_unknown(id, true, nil),
    do:
      unknown(
        id,
        :weights_hash,
        :not_recorded_yet,
        "no engine observation of this local deployment has been captured"
      )

  defp weights_unknown(id, true, %{facts: facts}) do
    if get_in(facts || %{}, ["artifact", "value"]),
      do: nil,
      else:
        unknown(id, :weights_hash, :not_recorded_yet, "the engine reported no artifact digest")
  end

  defp weights_unknown(id, _hosted, _deployment),
    do:
      unknown(
        id,
        :weights_hash,
        :not_observable_from_proxy,
        "a hosted provider does not disclose the weights behind its endpoint"
      )

  defp service(backend_id, backend, rows, performance) do
    id = service_id(backend_id)

    auth_modes =
      rows |> Enum.flat_map(& &1.auth_modes) |> Enum.uniq() |> Enum.sort()

    facts =
      if(backend, do: Sources.service_facts(backend), else: %{})
      |> put_fact(:auth_modes_seen, observed_list(auth_modes))
      |> Map.put(:models_served, observed(length(rows)))
      |> Map.merge(performance_facts(performance))

    self_hosted? = Sources.self_hosted?(backend)

    %{
      component: %{
        kind: :service,
        id: id,
        name: backend_id,
        version: fact_value(facts, :deployment_revision),
        supplier: if(self_hosted?, do: nil, else: Map.get(facts, :provider)),
        producer: nil,
        purl: nil,
        basis: :observed,
        confidence: nil,
        facts: facts,
        evidence: rows |> fold_usage() |> request_evidence(sessions: nil)
      },
      relationships: [],
      unknowns:
        service_unknowns(id, backend, facts) ++
          if(self_hosted?, do: [self_hosted_supplier_unknown(id, backend)], else: []) ++
          if(auth_modes == [],
            do: [
              unknown(
                id,
                :auth_modes_seen,
                :not_recorded_yet,
                "no request in the window recorded how it authenticated to the gateway"
              )
            ],
            else: []
          ) ++ performance_unknowns(id, performance)
    }
  end

  defp service_unknowns(id, nil, _facts),
    do: [
      unknown(
        id,
        :configuration,
        :needs_operator_declaration,
        "this backend is no longer in the gateway topology; only its ledger rows remain"
      )
    ]

  defp service_unknowns(id, backend, facts) do
    if Sources.local?(backend) do
      []
    else
      [
        unless Map.has_key?(facts, :region) do
          unknown(
            id,
            :hosting_region,
            :needs_operator_declaration,
            "the configuration does not state where the provider hosts this endpoint"
          )
        end,
        unknown(
          id,
          :data_retention_terms,
          :needs_operator_declaration,
          "the provider's retention terms are a contract, not traffic"
        ),
        unknown(
          id,
          :training_use_terms,
          :needs_operator_declaration,
          "whether the provider trains on this traffic is a contract, not traffic"
        )
      ]
      |> Enum.reject(&is_nil/1)
    end
  end

  defp put_fact(facts, _key, nil), do: facts
  defp put_fact(facts, key, fact), do: Map.put(facts, key, fact)

  defp fact_value(facts, key) do
    case Map.get(facts, key) do
      %{value: value} -> value
      nil -> nil
    end
  end
end
