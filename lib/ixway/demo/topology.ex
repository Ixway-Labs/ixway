defmodule Ixway.Demo.Topology do
  @moduledoc """
  Inert fictional topology for the local showcase settings pages.

  All three declared tiers are synthetic, disabled deployments at literal IPv4
  loopback addresses. There is no provider credential, token-count service,
  engine telemetry or external routing strategy. This is representative
  configuration, not an executing gateway rehearsal or a performance claim.
  The single supported snapshot is canonicalized by the ordinary topology
  validator; changing it requires a separately qualified demo revision.
  """
  alias Ixway.Demo.{Personas, Safety}
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{GatewayConfig, Settings}

  @tiers [{"efficient", "light"}, {"balanced", "standard"}, {"capable", "frontier"}]

  @doc "The authored JSON-safe configuration, before ordinary canonicalization."
  @spec document() :: map()
  def document do
    targets = Enum.map(@tiers, fn {tier, _class} -> target(tier) end)

    %{
      "backends" =>
        Enum.map(@tiers, fn {tier, _} ->
          %{
            "id" => "demo-#{tier}",
            "engine" => "local",
            "location" => "local",
            "dialect" => "openai_chat",
            "base_url" => "http://127.0.0.1:9/v1",
            "lifecycle" => "disabled",
            "auth" => "none",
            "credentials" => [],
            "models" => [model(tier)],
            "supports_count_tokens" => false,
            "telemetry" => nil,
            "trace_context" => "strip"
          }
        end),
      "aliases" =>
        Enum.map(@tiers, fn {tier, _} ->
          %{
            "name" => "ixway/demo-#{tier}",
            "display_name" => "Fixture #{tier} (disabled)",
            "targets" => [target(tier)]
          }
        end),
      "intents" => [
        %{
          "name" => "ixway/demo-auto",
          "capability" => "standard",
          "display_name" => "Fixture auto (disabled)",
          "targets" => targets,
          "mode" => "shadow",
          "pin" => false,
          "placement" => "off"
        }
      ],
      "declared_capabilities" =>
        Enum.map(@tiers, fn {tier, class} ->
          Map.merge(target(tier), %{"class" => class, "capabilities" => ["tools"]})
        end),
      "policies" => [],
      "baseline" => nil
    }
  end

  defp model(tier), do: "ixway-demo/#{tier}-v2"
  defp target(tier), do: %{"backend" => "demo-#{tier}", "model" => model(tier)}

  @doc "Canonical configuration from the normal validate/preview/runtime path."
  @spec validated() ::
          {:ok, %{document: map(), runtime: keyword(), catalogue: term()}} | {:error, term()}
  def validated do
    with {:ok, canonical} <- GatewayConfig.validate(document()),
         {:ok, preview} <- GatewayConfig.preview(canonical) do
      {:ok,
       %{
         document: canonical,
         runtime: GatewayConfig.to_runtime!(canonical),
         catalogue: preview.catalogue
       }}
    end
  end

  @doc "True only for the qualified inert runtime snapshot."
  @spec safe_runtime?(runtime :: term()) :: boolean()
  def safe_runtime?(runtime) when is_list(runtime) do
    case validated() do
      {:ok, %{runtime: expected}} -> runtime == expected
      _ -> false
    end
  end

  def safe_runtime?(_), do: false

  @doc "Checks the actual published configuration, including its stored source."
  @spec installed?() :: boolean()
  def installed? do
    case validated() do
      {:ok, %{runtime: expected}} ->
        current = GatewayConfig.current_with_metadata()
        current.source == :store and current.config == expected

      _ ->
        false
    end
  end

  @doc "The running registry contains precisely the disabled authored deployments."
  @spec running_safe?() :: boolean()
  def running_safe? do
    case validated() do
      {:ok, %{runtime: runtime}} ->
        expected = Enum.map(runtime[:backends], &Backend.from_config!/1)

        Enum.sort_by(Registry.backends(), & &1.id) ==
          Enum.sort_by(expected, & &1.id)

      _ ->
        false
    end
  end

  @doc "Persists the snapshot through checked settings as the normally authenticated owner."
  @spec install(context :: Safety.context()) :: {:ok, map()} | {:error, term()}
  def install(context) do
    with :ok <- Safety.validate_context(context, phase: :showcase),
         {:ok, validated} <- validated() do
      if installed?() do
        {:ok, report(validated)}
      else
        Personas.with_session(context, :owner, &persist(&1, validated))
      end
    end
  end

  defp persist(caller, validated) do
    with {:ok, _resolved} <-
           Settings.put_checked(
             caller,
             "gateway.topology",
             validated.document,
             Settings.revision("gateway.topology"),
             "demo-fixture-v2"
           ) do
      if installed?(), do: {:ok, report(validated)}, else: {:error, :topology_not_published}
    end
  end

  defp report(validated),
    do: %{
      provenance: "synthetic_fixture_configuration",
      deployments: length(validated.runtime[:backends]),
      enabled_deployments: 0,
      provider_calls: 0,
      catalogue: validated.catalogue
    }
end
