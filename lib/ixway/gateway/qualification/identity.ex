defmodule Ixway.Gateway.Qualification.Identity do
  @moduledoc "Bounded deployment and gateway-treatment identity for strict task grants."
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.Operator.Settings

  @deployment_fields ~w(id base_url dialect provider transport_provider engine location resource_group resource_authority replica_group deployment_revision max_parallel provider_options auth credentials codex_account_id subscription)a
  @settings ~w(shaping.enabled shaping.families shaping.retrieval shaping.deadline_ms shaping.max_block_bytes shaping.breaker_threshold shaping.breaker_cooldown_ms prompt_cache.enabled prompt_cache.provider_limit prompt_cache.anthropic_mode prompt_cache.anthropic_ttl prompt_cache.openai_explicit_enabled prompt_cache.openai_key_enabled)
  @modules [
    Ixway.Shape,
    Ixway.PromptCache,
    Ixway.PromptCache.Splicer,
    Ixway.Egress.RequestControls,
    Ixway.Gateway.RequestFacts,
    Ixway.Gateway.Qualification.Authority,
    Ixway.Gateway.Qualification.Work,
    Ixway.Gateway.Qualification.Cohort,
    Ixway.Gateway.Qualification.Contract,
    Ixway.Gateway.Qualification.Eligibility,
    Ixway.Egress.ReqLLM,
    Ixway.Egress.ReqLLM.Projection,
    Ixway.Egress.ReqLLM.Response,
    Ixway.Egress.StreamEncoder,
    Ixway.Egress.ResponsesSSEEncoder,
    Ixway.Egress.TranslatedReasoning
  ]

  @doc "Fingerprints a concrete deployment and model for matching qualification evidence."
  @spec deployment(backend :: map(), model :: String.t()) :: String.t()
  def deployment(backend, model) do
    Contract.digest(%{
      contract: 1,
      backend: backend |> Map.take(@deployment_fields) |> put_api_prefix(backend),
      model: model,
      profile: Map.get(backend.model_profiles, model)
    })
  end

  # A declared API prefix moves the deployment as much as its base URL does.
  # Absent, the digest stays the one recorded before the field existed.
  defp put_api_prefix(fields, %{api_prefix: prefix}) when is_binary(prefix),
    do: Map.put(fields, :api_prefix, prefix)

  defp put_api_prefix(fields, _backend), do: fields

  @doc "Binds the wire dialect and gateway revision to the qualified treatment."
  @spec treatment(dialect :: atom(), gateway_revision :: binary()) :: String.t()
  def treatment(dialect, gateway_revision) do
    Contract.digest(%{
      contract: 1,
      dialect: dialect,
      gateway_revision: gateway_revision,
      dependencies: Enum.map([:req_llm, :jason], &{&1, Application.spec(&1, :vsn)}),
      settings: Map.new(@settings, &{&1, Settings.value!(&1)}),
      modules: Enum.map(@modules ++ Ixway.Shape.allowed_families(), &{&1, &1.module_info(:md5)})
    })
  end
end
