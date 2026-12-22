defmodule Ixway.Gateway.Baseline do
  @moduledoc """
  The declared counterfactual baseline (docs/architecture.md#purpose-and-audiences).

  "Absent ixway, this traffic goes to Sonnet 5" — stated by the customer,
  recorded immutably and effective-dated. If we chose it we would choose
  expensively.

  ## `basis`

  Since ADR-0270 the default measure of a saving is the model each request
  asked for, not this declaration: absent ixway, the request goes where its
  client sent it, and that is recorded on the request rather than inferred.
  `basis` says what the declaration is for:

  * `:requested` (the default): the declaration is the **fallback**, priced
    only for a request that named no priceable model, such as a routing
    profile or an alias (`Ixway.Pricing.BaselineBasis`);
  * `:declared`: the declaration **overrides** the requested model on every
    request, for an organization that wants one fixed reference. This is the
    behaviour before ADR-0270.

  No declaration at all is requested mode with no fallback.

  ## Why this is a struct and not the bare map it was

  The baseline is the denominator of every savings figure, which an operator
  may report or settle terms on. It was an untyped two-key map inserted into ETS unvalidated, so a
  typo in `model` produced UNPRICED rows forever and a misspelled
  `effective_from` silently priced from the beginning of time.

  ## Cap terms

  The declaration must carry optional **volume/budget-cap** terms —
  "Sonnet 5 up to $X/mo" — not just a model name; retrofitting them is the
  same trap as retrofitting the price table's time dimension. Savings
  volume is endogenous: agent traffic routed to cheap local models generates
  "savings" on requests the organization would never have authorized at
  frontier prices, and a cap-aware baseline is the schema-level prerequisite for any
  honest answer to that.

  The caps are **carried and recorded, not yet enforced**. Enforcement is a
  later decision; being unable to express the term is what would
  be unrecoverable, and that is what this closes.

  ## `backend`

  The provider the traffic would otherwise have gone to, named by a backend
  id. Refresh provider pricing writes only provider-scoped catalogue rows, and
  a model-only baseline reads only rows with no provider, so on a refreshed
  installation it priced nothing.
  Optional so a deployment's existing declaration still loads; a baseline
  without one is priced only by unscoped rows and overrides.

  ## `ref`

  Every counterfactual row must record a "baseline declaration
  reference" among its inputs. `ref` is that handle — a contract id, an
  amendment number, whatever identifies *which* declaration priced the row, so
  a re-declaration re-derives history instead of quietly restating it.
  """

  @enforce_keys [:model]
  defstruct [
    :model,
    :backend,
    :effective_from,
    :effective_to,
    :ref,
    :monthly_cap_usd,
    :monthly_cap_tokens,
    basis: :requested
  ]

  @type t :: %__MODULE__{
          model: String.t(),
          basis: :requested | :declared,
          backend: String.t() | nil,
          effective_from: DateTime.t() | nil,
          effective_to: DateTime.t() | nil,
          ref: String.t() | nil,
          monthly_cap_usd: Decimal.t() | nil,
          monthly_cap_tokens: pos_integer() | nil
        }

  @doc """
  Builds a baseline from config, raising on anything malformed.

  Raising at boot is deliberate. A baseline that fails to load leaves the
  gateway serving traffic while recording no billing substrate at all, and
  that is indistinguishable from having no baseline until someone tries to
  report a quarter of savings from it.
  """
  @spec from_config!(map() | keyword() | nil) :: t() | nil
  def from_config!(nil), do: nil

  def from_config!(config) when is_list(config), do: config |> Map.new() |> from_config!()

  def from_config!(%__MODULE__{} = baseline), do: baseline

  def from_config!(%{} = config) do
    model = fetch_model!(config)

    %__MODULE__{
      model: model,
      basis: basis!(config[:basis]),
      backend: string(config[:backend]),
      effective_from: datetime!(config, :effective_from),
      effective_to: datetime!(config, :effective_to),
      ref: string(config[:ref]),
      monthly_cap_usd: decimal!(config, :monthly_cap_usd),
      monthly_cap_tokens: positive_integer!(config, :monthly_cap_tokens)
    }
  end

  defp fetch_model!(config) do
    case string(config[:model]) do
      nil ->
        raise ArgumentError,
              "baseline requires a :model — it is the denominator of every savings figure " <>
                "and may never be inferred"

      model ->
        model
    end
  end

  defp basis!(value) when value in [nil, :requested, "requested"], do: :requested
  defp basis!(value) when value in [:declared, "declared"], do: :declared

  defp basis!(other),
    do:
      raise(ArgumentError, "baseline basis must be requested or declared, got #{inspect(other)}")

  defp datetime!(config, key) do
    case config[key] do
      nil -> nil
      %DateTime{} = value -> value
      other -> raise ArgumentError, "baseline #{key} must be a DateTime, got #{inspect(other)}"
    end
  end

  defp decimal!(config, key) do
    case config[key] do
      nil ->
        nil

      %Decimal{} = value ->
        value

      value when is_binary(value) ->
        Decimal.new(value)

      value when is_integer(value) ->
        Decimal.new(value)

      other ->
        raise ArgumentError, "baseline #{key} must be a Decimal-able, got #{inspect(other)}"
    end
  end

  defp positive_integer!(config, key) do
    case config[key] do
      nil ->
        nil

      value when is_integer(value) and value > 0 ->
        value

      other ->
        raise ArgumentError, "baseline #{key} must be a positive integer, got #{inspect(other)}"
    end
  end

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil
end
