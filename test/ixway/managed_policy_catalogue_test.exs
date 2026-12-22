defmodule Ixway.ManagedPolicyCatalogueTest do
  @moduledoc """
  The closed catalogues ADR-0252 adds to `Ixway.ManagedPolicy`: every
  deployment-owned setting declares how a managed customer sees it, and the
  shipped allowlists and topology field split name everything the source has.
  """

  use ExUnit.Case, async: true

  alias Ixway.ManagedPolicy
  alias Ixway.ManagedPolicy.Gateway
  alias Ixway.Operator.GatewayConfig

  # `docs/management.md`, "Shown".
  @shown ~w(
    analytics.plausible_endpoint analytics.plausible_domain analytics.maintainer_endpoint
    analytics.minimum_export_events analytics.retention_days audit.retention_days
    gateway.max_body_bytes gateway.max_capture_bytes gateway.admission.max_in_flight
    gateway.admission.max_observe_pending gateway.stream_keepalive_ms
    retention.raw_capture_days retention.forget_content_days retention.ledger_days
    query.max_window_days query.row_cap query.statement_timeout_ms ask.mode ask.model
    ask.max_cost_usd_per_question ask.max_iterations ask.max_tool_calls ask.result_row_cap
    extract.backend extract.model
    routing.classifier.on_path routing.classifier.threshold routing.tariff_sources
    routing.task_intent.on_path
    mailer.from
  )

  test "every deployment-owned setting is classified shown or hidden, per the hosted table" do
    deployment = for {key, :deployment} <- ManagedPolicy.settings(), do: key

    assert Map.keys(ManagedPolicy.presentations()) |> Enum.sort() == Enum.sort(deployment)

    assert for({key, :shown} <- ManagedPolicy.presentations(), do: key) |> Enum.sort() ==
             Enum.sort(@shown)

    for key <- deployment do
      assert ManagedPolicy.presentation(key) in [:shown, :hidden]
    end
  end

  test "a customer setting is editable and an unclassified one fails closed to hidden" do
    assert ManagedPolicy.presentation("gateway.raw_capture") == :editable
    assert ManagedPolicy.presentation("gateway.topology") == :editable
    assert Gateway.topology_field_owner("subscription_owners") == :customer
    assert ManagedPolicy.presentation("new.unreviewed") == :hidden

    for key <- ~w(analytics.local_enabled analytics.maintainer_enabled) do
      assert ManagedPolicy.setting_owner(key) == :customer
      assert ManagedPolicy.presentation(key) == :editable
    end

    assert ManagedPolicy.setting_owner("analytics.maintainer_bearer_secret") == :deployment
    assert ManagedPolicy.presentation("analytics.maintainer_bearer_secret") == :hidden
  end

  test "ADR-0252's ownership moves" do
    for key <- ~w(gateway.topology routing.profiles routing.system_one.profiles) do
      assert ManagedPolicy.setting_owner(key) == :customer
    end

    assert ManagedPolicy.field_checked?("gateway.topology")
    assert ManagedPolicy.field_checked?("routing.system_one.profiles")
    refute ManagedPolicy.field_checked?("routing.profiles")
  end

  test "export destinations and their secrets stay the host's, and hidden" do
    for key <-
          ~w(metrics.otlp_endpoint metrics.otlp_bearer_secret execution.export_endpoint
                  execution.export_bearer_secret mailer.adapter mailer.api_key_secret mailer.domain) do
      assert ManagedPolicy.setting_owner(key) == :deployment
      assert ManagedPolicy.presentation(key) == :hidden
    end

    assert ManagedPolicy.presentation("mailer.from") == :shown
  end

  test "the shipped strategy list is every strategy under Ixway.Gateway.Routing" do
    {:ok, modules} = :application.get_key(:ixway, :modules)

    strategies =
      for module <- modules,
          ["Ixway", "Gateway", "Routing", _name] <- [Module.split(module)],
          Code.ensure_loaded?(module),
          function_exported?(module, :rank, 3),
          do: module

    assert Enum.sort(strategies) == Enum.sort(Gateway.shipped_strategies())
  end

  test "the shipped provider list is the reviewed provider inventory" do
    assert "anthropic" in Gateway.shipped_providers()
    assert "openai" in Gateway.shipped_providers()
    assert "nvidia" in Gateway.shipped_providers()

    for provider <- Gateway.shipped_providers() do
      assert String.to_existing_atom(provider) in ReqLLM.Providers.list()
    end
  end

  test "every top-level topology field is classified, and the baseline is the customer's" do
    assert Map.keys(Gateway.topology_fields()) |> Enum.sort() ==
             Enum.sort(GatewayConfig.top_level_fields())

    assert Gateway.topology_field_owner("baseline") == :customer
    assert Gateway.topology_field_owner("backends") == :checked
    assert Gateway.topology_field_owner("intents") == :checked
    assert Gateway.topology_field_owner("a_future_field") == :deployment
  end

  test "an unclassified top-level field must keep the host's value" do
    assert ["a_future_field is the host's"] =
             Gateway.refusals("gateway.topology", %{"a_future_field" => 1}, %{}, :static)

    assert [] =
             Gateway.refusals(
               "gateway.topology",
               %{"a_future_field" => 1},
               %{"a_future_field" => 1},
               :static
             )
  end
end
