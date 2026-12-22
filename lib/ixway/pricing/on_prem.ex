defmodule Ixway.Pricing.OnPrem do
  @moduledoc """
  Declared hardware-cost estimates, with separate marginal and amortized bases.

  Gateway occupancy is not physical utilization or proof of exclusive hardware
  use. These estimates support diagnostics; hardware-derived ledger prices need
  interval-level physical allocation evidence. See `docs/local-inference-fleet.md`.

  Three numbers, never one, matching OpenCost's `usage` / `allocation` split:

  | basis | meaning | what it is for |
  | --- | --- | --- |
  | `:marginal` | delta power only, near-zero on idle owned hardware | **route on this** |
  | `:amortized_observed` | capital + idle draw spread over measured utilization | **report and plan on this** |
  | `:amortized_saturated` | the same, if the box were fully busy | capacity planning |

  ## Why utilization has to be measured, not configured

  A cached constant `$/1M` cannot describe all utilization levels. Capital and idle draw accrue
  per wall-clock hour whether or not anyone is using the box, so the cost
  *per request* is inversely proportional to how busy it was. A mostly-idle
  Mac Mini charges its whole monthly capital to a handful of requests; the
  same hardware at 80% utilization charges each request almost nothing.

  So the fixed component is divided by observed utilization, and utilization
  is measured from the requests the gateway itself served
  (`Ixway.Gateway.Utilization`). A backend with no observations yet reports
  `:unknown` rather than a number, because a confident cost derived from no
  data is the "silent $0" problem wearing a different hat.

  ## Why this matters more than the per-token number

  An honesty check: at realistic single-tenant utilization,
  self-hosting on rented GPUs *loses* to a serverless API on pure $/token, and
  crossover sits around 72% sustained utilization. "Cheaper per token" is the
  weaker claim. What is defensible is that ixway is the only component that can
  tell you whether your on-prem is actually winning, because it sees the API
  bill and the amortized hardware cost in the same ledger — and that report is
  valuable whichever way the answer comes out.
  """

  alias Ixway.Gateway.Utilization

  # Average hours in a month, for spreading monthly capital across wall-clock.
  @hours_per_month 730

  @typedoc """
  Hardware facts for one backend, declared on `Backend.cost_model`.

  `idle_watts` and `peak_watts` bracket the draw; `capital_usd` over
  `amortization_months` is the hardware write-down. Everything is per *host*,
  not per model — a box running three models still has one power bill.
  """
  @type model :: %{
          optional(:idle_watts) => number(),
          optional(:peak_watts) => number(),
          optional(:usd_per_kwh) => number(),
          optional(:capital_usd) => number(),
          optional(:amortization_months) => number()
        }

  @type basis :: :marginal | :amortized_observed | :amortized_saturated

  @type breakdown :: %{
          required(:marginal) => Decimal.t(),
          required(:amortized_saturated) => Decimal.t(),
          required(:amortized_observed) => Decimal.t() | nil,
          required(:utilization) => float() | nil,
          required(:duration_ms) => non_neg_integer()
        }

  @doc """
  Costs one request against a backend's declared hardware model.

  Returns `:unknown` when the backend declares no cost model — the honest
  answer, and the one that keeps the row UNPRICED rather than inventing a
  number the operator never supplied.
  """
  @spec compute(model :: model() | nil, backend_id :: String.t(), duration_ms :: integer()) ::
          {:ok, breakdown()} | :unknown
  def compute(nil, _backend_id, _duration_ms), do: :unknown

  def compute(%{} = model, backend_id, duration_ms)
      when is_binary(backend_id) and is_integer(duration_ms) and duration_ms >= 0 do
    if model_complete?(model),
      do: declared_compute(model, backend_id, duration_ms),
      else: :unknown
  end

  def compute(_model, _backend_id, _duration_ms), do: :unknown

  defp declared_compute(model, backend_id, duration_ms) do
    hours = duration_ms / 3_600_000

    # Delta power: what serving this request cost *over* leaving the box on.
    # On owned, otherwise-idle hardware this is genuinely near zero, which is
    # exactly why it is the right number to route on and the wrong one to
    # report.
    marginal = usd(hours * delta_kw(model) * usd_per_kwh(model))

    # Capital plus idle draw accrue per wall-clock hour regardless of load.
    fixed_per_hour = capital_per_hour(model) + idle_kw(model) * usd_per_kwh(model)
    saturated = Decimal.add(marginal, usd(hours * fixed_per_hour))

    {observed, utilization} = observed_cost(marginal, hours, fixed_per_hour, backend_id)

    {:ok,
     %{
       marginal: marginal,
       amortized_observed: observed,
       amortized_saturated: saturated,
       utilization: utilization,
       duration_ms: duration_ms
     }}
  end

  @doc "Whether the legacy serialized estimate can be applied without multiplying a shared resource's power cost."
  @spec ledger_basis_complete?(map()) :: boolean()
  def ledger_basis_complete?(backend),
    do: is_nil(Map.get(backend, :resource_group)) and Map.get(backend, :max_parallel) in [nil, 1]

  @doc "Allocates one declared resource budget over observed intervals; never a measured energy bill."
  @spec resource_window(model() | nil, map()) :: {:ok, map()} | :unknown
  def resource_window(
        model,
        %{
          complete?: true,
          request_ms: request_ms,
          occupied_ms: occupied_ms,
          window_ms: window_ms,
          by_backend_ms: durations
        } = window
      )
      when is_map(model) and request_ms > 0 and window_ms > 0 do
    if model_complete?(model) and cost_basis_matches?(model, window) do
      marginal = usd(occupied_ms / 3_600_000 * delta_kw(model) * usd_per_kwh(model))

      fixed =
        usd(
          window_ms / 3_600_000 * (capital_per_hour(model) + idle_kw(model) * usd_per_kwh(model))
        )

      total = Decimal.add(marginal, fixed)

      {:ok,
       %{
         source: :estimated_declared_power,
         marginal: marginal,
         fixed: fixed,
         total: total,
         allocations: allocate(total, durations, request_ms),
         occupied_ms: occupied_ms,
         window_ms: window_ms,
         physical_utilization: nil
       }}
    else
      :unknown
    end
  end

  def resource_window(_, _), do: :unknown

  @doc "Canonical physical cost facts retained with immutable dispatch evidence."
  @spec declared_facts(map() | nil) :: map() | nil
  def declared_facts(model) when is_map(model) do
    Map.new(
      [:idle_watts, :peak_watts, :usd_per_kwh, :capital_usd, :amortization_months],
      fn key ->
        value = Map.get(model, key, model[Atom.to_string(key)])
        {key, canonical_fact(value)}
      end
    )
  end

  def declared_facts(_model), do: nil

  defp canonical_fact(value) when is_float(value) and value >= 0 and value <= 1.0e12,
    do: if(trunc(value) == value, do: trunc(value), else: value)

  defp canonical_fact(value), do: value

  defp cost_basis_matches?(model, %{immutable_cost_models: [declared]}) when is_map(declared),
    do: declared_facts(model) == declared

  defp cost_basis_matches?(_model, %{immutable_cost_models: _models}), do: false
  defp cost_basis_matches?(_model, _legacy_projection), do: true

  @doc "Whether declared hardware facts support a complete power and capital estimate. Missing is distinct from explicit zero."
  @spec model_complete?(model() | nil) :: boolean()
  def model_complete?(model) when is_map(model),
    do:
      Enum.all?([:idle_watts, :peak_watts, :usd_per_kwh, :capital_usd], fn key ->
        value = model[key]
        is_number(value) and value >= 0 and value <= 1.0e12
      end) and model.peak_watts >= model.idle_watts and
        (model.capital_usd == 0 or
           (is_number(model[:amortization_months]) and model.amortization_months >= 0.001 and
              model.amortization_months <= 120_000))

  def model_complete?(_model), do: false

  defp allocate(total, durations, request_ms) do
    sorted = Enum.sort(durations)
    {earlier, last} = Enum.split(sorted, max(length(sorted) - 1, 0))

    allocations =
      Map.new(earlier, fn {id, duration} ->
        {id,
         Decimal.mult(total, Decimal.from_float(duration / request_ms)) |> Decimal.round(6, :down)}
      end)

    used = Enum.reduce(Map.values(allocations), Decimal.new(0), &Decimal.add/2)

    case last do
      [{id, _}] -> Map.put(allocations, id, Decimal.sub(total, used))
      [] -> allocations
    end
  end

  defp observed_cost(marginal, hours, fixed_per_hour, backend_id) do
    case Utilization.observed(backend_id) do
      :unknown ->
        # No measurement yet. Reporting the saturated number here would
        # understate the cost of a mostly-idle box by the largest factor the
        # plan warns about, so report nothing.
        {nil, nil}

      utilization when utilization > 0 ->
        {Decimal.add(marginal, usd(hours * fixed_per_hour / utilization)), utilization}

      _zero ->
        {nil, nil}
    end
  end

  @doc "Which basis the ledger's headline `cost_usd` uses for local backends."
  @spec reporting_basis() :: basis()
  def reporting_basis, do: :amortized_observed

  # A month, for comparing a recurring cost against a recurring spend. 730 is
  # the conventional hours-per-month (8760/12) rather than 24×30 — a capacity
  # decision compared against a monthly cloud bill should use the same month
  # the bill does.
  @hours_per_month 730

  @doc """
  What one more box of this declared shape costs per month, capital and idle
  draw only.

  Deliberately *fixed* cost, with no load term: the question this answers is
  "would buying another node have been cheaper than the cloud spend it would
  have absorbed", and the marginal power of the work it does is noise beside
  the capital. Returns `:unknown` when no cost model is declared — the same
  posture as `compute/3`, because inventing a hardware price the operator
  never supplied is worse than saying nothing.
  """
  @spec monthly_fixed_usd(model :: model() | nil) :: {:ok, Decimal.t()} | :unknown
  def monthly_fixed_usd(nil), do: :unknown

  def monthly_fixed_usd(%{} = model) do
    per_hour = capital_per_hour(model) + idle_kw(model) * usd_per_kwh(model)

    if model_complete?(model) and per_hour > 0,
      do: {:ok, usd(per_hour * @hours_per_month)},
      else: :unknown
  end

  def monthly_fixed_usd(_model), do: :unknown

  # Six decimal places, matching the price table's resolution. Local costs are
  # small enough that truncating earlier would round a real cost to zero — a
  # silent $0, arrived at by rounding instead of by omission.
  defp usd(value) when is_number(value) do
    value |> :erlang.float() |> Decimal.from_float() |> Decimal.round(6)
  end

  defp delta_kw(model),
    do: max(watts(model, :peak_watts, 0) - watts(model, :idle_watts, 0), 0) / 1000

  defp idle_kw(model), do: watts(model, :idle_watts, 0) / 1000

  defp watts(model, key, default) do
    case Map.get(model, key, default) do
      value when is_number(value) and value >= 0 -> value
      _other -> default
    end
  end

  defp usd_per_kwh(model) do
    case Map.get(model, :usd_per_kwh, 0) do
      value when is_number(value) and value >= 0 -> value
      _other -> 0
    end
  end

  defp capital_per_hour(model) do
    capital = Map.get(model, :capital_usd, 0)
    months = Map.get(model, :amortization_months, 0)

    if is_number(capital) and is_number(months) and months > 0 do
      capital / (months * @hours_per_month)
    else
      0
    end
  end
end
