defmodule IxwayWeb.Configure.BenchmarkMatchChange do
  @moduledoc """
  An operator confirming that a benchmark publisher's label names a served
  model (ADR-0084 decision 3), reviewed with the Providers page's draft.

  The label was a `proposed_fuzzy` match: it differs from the model id only
  by a date or its spelling, and nothing scored through it. Saving makes it
  the operator's own mapping and re-fetches the source in the background
  (`Ixway.Capabilities.SeedWorker`), so the model's benchmark suggestion
  appears once that job has run, not at Save.
  """
  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Access
  alias Ixway.Capabilities
  alias IxwayWeb.ProviderManagerComponent

  @doc "Builds a review item linking the publisher's label to a served model."
  @spec change(source :: String.t(), label :: String.t(), model_ref :: String.t()) :: map()
  def change(source, label, model_ref) do
    %{
      key: "benchmark-match:" <> source <> "/" <> label,
      object: __MODULE__,
      payload: %{source: source, label: label, model: model_ref},
      revision: model_ref
    }
  end

  @impl true
  def review_entry(%{payload: payload}) do
    %{
      label: "Benchmark name “#{payload.label}”",
      scope: "Instance",
      before: "Proposed match for #{payload.model}",
      after: "Confirmed as #{payload.model}",
      consequences: [
        "#{display_name(payload.source)} is fetched again in the background; its scores " <>
          "for this label then suggest a quality class for #{payload.model}.",
        "No quality class changes until you choose one."
      ]
    }
  end

  @impl true
  def commit(scope, %{payload: payload}) do
    with :ok <- Access.authorize(scope, :configure_gateway),
         {:ok, result} <-
           Capabilities.confirm_match(
             payload.source,
             payload.label,
             payload.model,
             scope.user && "configure:user:#{scope.user.id}"
           ) do
      Ixway.Commands.after_commit(fn ->
        Phoenix.LiveView.send_update(ProviderManagerComponent,
          id: "backend-management",
          benchmarks_changed: true
        )
      end)

      {:ok, result}
    end
  end

  defp display_name(source) do
    case Capabilities.source(source) do
      %{display_name: name} when is_binary(name) -> name
      _unknown -> source
    end
  end
end
