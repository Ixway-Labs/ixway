defmodule Ixway.Admin.Operations.PricesSeed do
  @moduledoc """
  Seed provider prices from the catalogue, as a background operation.

  Tier 1. See `Ixway.Admin.Operation`.

  This is Refresh provider pricing, through `Ixway.Pricing.Refresh`, the same
  path Settings › Model Pricing's review uses: it needs `configure_pricing` with
  assurance (never `maintenance_run`, which ADR-0281 decision 7 bars), is
  refused on a hosted installation, and queues the `pricing_seed` operation
  with source `"mcp"`. The fence is a digest of the catalogue dry run's
  counts and the catalogue version, so a refresh whose effect moved since the
  plan was described is refused.

  ## After topology changes in the same plan

  When earlier operations of the plan change the gateway topology (a
  `provider.add`), `describe/3` runs the dry run over the backends of the
  topology as the plan will have left it (`Ixway.Admin.Operations.planned_topology/1`),
  so the preview counts the new provider's catalogue models. The fence is
  then `%{"topology" => "planned", "preview" => digest}`, and apply checks it
  with the dry run over the stored topology's backends, which by then
  include what the earlier operations wrote in the same transaction. The
  queued refresh reviews the served registry when it runs, after the plan
  commits and the registry reloads.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations
  alias Ixway.Gateway.Backend
  alias Ixway.Operator.{Connections, GatewayConfig, Refusal}
  alias Ixway.Pricing.Refresh

  @impl true
  def kind, do: "prices.seed"

  @impl true
  def tier, do: 1

  @impl true
  def summary,
    do:
      "Refresh provider prices from the bundled catalogue for every configured backend: {}, " <>
        "including providers added earlier in the same plan. Runs in the background; history " <>
        "is never rewritten."

  @impl true
  def input_schema,
    do: %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

  @impl true
  def cast(args) when args == %{}, do: {:ok, %{}}

  def cast(args) when is_map(args),
    do:
      {:error,
       "prices.seed takes no arguments; got #{Enum.join(Enum.sort(Map.keys(args)), ", ")}."}

  def cast(_args), do: {:error, "prices.seed takes no arguments."}

  @impl true
  def permitted?(scope, _params), do: Access.permitted_for?(scope, :configure_pricing, nil)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, _params, prior) do
    document = Operations.planned_topology(prior)
    planned? = document != Connections.stored_document()
    opts = if planned?, do: [backends: backends(document)], else: []

    with :ok <- writable(),
         {:ok, preview} <- preview(opts) do
      {:ok,
       %{
         label: "Refresh provider pricing",
         target: "price table",
         before: "catalogue in force",
         after: "adds #{preview["inserted"]} rates, closes #{preview["closed"]}",
         consequences: Refresh.consequences(preview) ++ planned_note(planned?),
         fence: fence(preview, planned?),
         egress: []
       }}
    end
  end

  defp planned_note(true),
    do: [
      "The counts include the backends that earlier operations of this plan add or change, " <>
        "as the plan will leave them."
    ]

  defp planned_note(false), do: []

  defp fence(preview, true), do: %{"topology" => "planned", "preview" => Refresh.fence(preview)}
  defp fence(preview, false), do: Refresh.fence(preview)

  # The backends a topology document serves, as the registry loads them; a
  # backend the registry would refuse to load is left out, as it is there
  # (`Ixway.Gateway.Registry`).
  defp backends(document) do
    document
    |> Map.get("backends", [])
    |> Enum.flat_map(fn config ->
      try do
        [config |> GatewayConfig.runtime_backend!() |> Backend.from_config!()]
      rescue
        _invalid in [ArgumentError, KeyError] -> []
      end
    end)
  end

  defp writable do
    case Refresh.writable?() do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Prices cannot be refreshed here: #{Refusal.sentence(reason)}."}
    end
  end

  defp preview(opts) do
    case Refresh.preview(opts) do
      {:ok, preview} -> {:ok, preview}
      {:error, reason} -> {:error, "The catalogue preview failed: #{Refusal.sentence(reason)}."}
    end
  end

  @impl true
  def apply(scope, _params, fence) when is_binary(fence), do: request(scope, fence, [])

  # Earlier operations of the plan have written the topology in this
  # transaction, so the stored document is what the preview was planned on.
  def apply(scope, _params, %{"topology" => "planned", "preview" => fence})
      when is_binary(fence),
      do: request(scope, fence, backends: backends(Connections.stored_document()))

  def apply(_scope, _params, _fence), do: {:error, "The plan's fence is not a catalogue digest."}

  defp request(scope, fence, opts) do
    case Refresh.request(scope, "mcp", fence, opts) do
      {:ok, _operation} ->
        {:ok, %{summary: "Price refresh queued"}}

      {:error, :stale_revision} ->
        {:error,
         "The catalogue or the price table changed after this plan was made; propose the plan again."}

      {:error, reason} ->
        {:error, "Prices were not refreshed: #{Refusal.sentence(reason)}."}
    end
  end
end
