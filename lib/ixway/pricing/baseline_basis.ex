defmodule Ixway.Pricing.BaselineBasis do
  @moduledoc """
  Which model a request's saving is measured against (ADR-0270).

  Two modes, read from the declared baseline's `basis`
  (`Ixway.Gateway.Baseline`):

  * `:requested`, the default. A request is priced against the model its
    client asked for: absent ixway, that is where it would have gone. The
    declared baseline, when there is one, stands in only where the request
    named no priceable model.
  * `:declared`. Every request is priced against the one declared model,
    as before ADR-0270. An organization that wants one fixed reference for
    every request chooses this.

  ## The rule in requested mode

  1. A client that named a routing profile or an alias named no model, so
     there is no requested price. The declared baseline stands in
     (`declared_fallback`, reason `routing_profile` or `alias`).
  2. Otherwise the requested model is priced in the first scope that holds a
     rate for it (an input or output row in effect at the request's time):
     the backend that served the request, then each backend that serves the
     requested model by name in registry order, then rows scoped to no
     provider. That is the price the request would have paid where it would
     otherwise have gone. Within the chosen scope pricing is
     `Ixway.Pricing.cost/4`'s, so a meter it lacks leaves the baseline
     unpriced, never $0.
  3. A requested model with no rate in any scope:
     * served exactly as asked (`resolved_model == requested_model`): the
       baseline is unpriced. The request was not rerouted, so pricing it
       against another model would record a saving ixway did not make.
     * otherwise the declared baseline stands in (`declared_fallback`,
       reason `unpriced_model`);
     * with no declared baseline in force, the baseline is unpriced.

  A request served by exactly the model it asked for, at the price it asked
  for, saves nothing by construction. That is the correct answer, not a
  defect.

  Every result records its basis in `inputs["baseline_basis"]`
  (`requested`, `declared_fallback` or `declared_override`). Requested-mode
  rows, fallbacks included, carry methodology version 4; declared mode keeps
  version 3, so a savings window never adds the two methods together without
  saying so (`Ixway.Billing.Savings.statement/3`).

  Off the request path, like all settlement pricing, and in memory: the
  price table and the registry are ETS and `:persistent_term` snapshots.
  """

  alias Ixway.Gateway.Registry
  alias Ixway.Pricing.{Counterfactual, Table}

  @meters ~w(input output)

  @typedoc "The request facts the basis reads; an `Ixway.Observe.Envelope` carries them."
  @type request :: %{
          :requested_model => String.t() | nil,
          :resolved_model => String.t() | nil,
          :backend_id => String.t() | nil,
          :requested_at => DateTime.t(),
          optional(:routing_decision) => map() | nil,
          optional(atom()) => term()
        }

  @doc "The baseline mode a declared baseline sets; no declaration is requested mode."
  @spec mode(declared :: map() | nil) :: :requested | :declared
  def mode(%{basis: :declared}), do: :declared
  def mode(_declared), do: :requested

  @doc """
  The counterfactual for one request under the deployment's baseline mode,
  or nil when there is nothing to measure against (no requested model and
  no declared baseline in force).
  """
  @spec compute(
          request :: request(),
          usage :: Ixway.Pricing.usage() | nil,
          actual_cost_usd :: Decimal.t() | nil,
          declared :: map() | nil
        ) :: Counterfactual.result() | nil
  def compute(request, usage, actual_cost_usd, declared \\ Registry.baseline())

  def compute(%{requested_at: at} = request, usage, actual, declared) do
    case mode(declared) do
      :declared ->
        declared
        |> plain()
        |> Map.put(:basis, "declared_override")
        |> Counterfactual.compute(usage, actual, at)

      :requested ->
        requested(request, usage, actual, declared)
    end
  end

  defp requested(%{requested_model: model} = request, usage, actual, declared)
       when is_binary(model) and model != "" do
    at = request.requested_at

    case requested_scope(request, model, at) do
      {:priced, backend} ->
        Counterfactual.compute(
          %{model: model, backend: backend, basis: "requested", requested_model: model},
          usage,
          actual,
          at
        )

      {:none, reason} ->
        fallback(declared, request, reason, usage, actual) ||
          Counterfactual.unpriced(
            %{model: model, basis: "requested", requested_model: model, unpriced_reason: reason},
            usage,
            at
          )
    end
  end

  # No model named at all: the declared baseline, if one is in force.
  defp requested(request, usage, actual, declared),
    do: fallback(declared, request, "no_model", usage, actual)

  defp fallback(nil, _request, _reason, _usage, _actual), do: nil

  # Served exactly as asked is never a fallback: see the moduledoc, rule 3.
  defp fallback(_declared, _request, "served_as_requested", _usage, _actual), do: nil

  defp fallback(declared, request, reason, usage, actual) do
    declared
    |> plain()
    |> Map.merge(%{
      basis: "declared_fallback",
      requested_model: request.requested_model,
      fallback_reason: reason
    })
    |> Counterfactual.compute(usage, actual, request.requested_at)
  end

  defp requested_scope(request, model, at) do
    cond do
      alias?(request, model) ->
        {:none, "alias"}

      profile?(request, model) ->
        {:none, "routing_profile"}

      backend = priced_backend(model, request.backend_id, at) ->
        {:priced, backend}

      unscoped_rate?(model, at) ->
        {:priced, nil}

      request.resolved_model == model ->
        {:none, "served_as_requested"}

      true ->
        {:none, "unpriced_model"}
    end
  end

  # The recorded decision says how the name resolved. Without one (a request
  # refused before routing), the registry's names are the backstop.
  defp alias?(%{routing_decision: %{resolved_via: :alias}}, _model), do: true
  defp alias?(%{routing_decision: %{resolved_via: _}}, _model), do: false
  defp alias?(_request, model), do: Registry.model_alias(model) != :error

  defp profile?(%{routing_decision: %{intent: model}}, model) when is_binary(model), do: true
  defp profile?(%{routing_decision: %{resolved_via: _}}, _model), do: false
  defp profile?(_request, model), do: Registry.intent(model) != :error

  # The serving backend first, then the backends that serve the model by
  # name. Only a row scoped to that backend counts here; unscoped rows are
  # the last scope, so a provider's own rate is never outranked by them.
  defp priced_backend(model, served, at) do
    served_by_name = model |> Registry.backends_serving() |> Enum.map(& &1.id)

    [served | served_by_name]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.find(fn backend -> rate?(model, at, &(&1.backend_id == backend), backend) end)
  end

  defp unscoped_rate?(model, at), do: rate?(model, at, &is_nil(&1.backend_id), nil)

  defp rate?(model, at, scoped?, backend) do
    Enum.any?(@meters, fn meter ->
      model |> Table.candidates(meter, at, backend) |> Enum.any?(scoped?)
    end)
  end

  defp plain(%_{} = struct), do: Map.from_struct(struct)
  defp plain(map) when is_map(map), do: map
end
