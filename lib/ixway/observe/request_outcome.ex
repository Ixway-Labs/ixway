defmodule Ixway.Observe.RequestOutcome do
  @moduledoc """
  How a request ended, as a question the ledger can be asked: `ok`,
  `failed`, `refused` or `cancelled`.

  The ledger stores four status tokens and they do not move. Two of the
  answers above are not tokens of their own: a policy refusal — a key held
  to its rate limit or budget — is stored as `gateway_error`, exactly like a
  real gateway fault, and only its recorded `error.dimension` tells the two
  apart (`Ixway.Gateway.Refusal.refused?/2`). So `outcome` is derived, never
  stored, and this module is that derivation for each reader that cannot
  call the others:

    * `of/2`, in memory — a broadcast row a live page folds in;
    * `clause/4`, an Ecto condition over `gateway_requests` — the filter
      binding the dashboards compose (`Ixway.Query.Bindings`). The refusal
      dimensions are read from `Ixway.Gateway.Refusal.dimensions/0` and
      bound as a parameter at query time, as the rollups' refusal count is;
    * the `outcome` column of the `ixq_requests` view, which the query
      surface reads. A view is fixed when its migration runs, so that
      migration spells the dimensions out rather than reading the live list
      (which would give a fresh database and an upgraded one different
      views). `Ixway.Query.RequestOutcomeAgreementTest` holds all three, and
      `IxwayWeb.RequestOutcome`'s presentation, to one fixture of every
      status and error shape, so a new refusal dimension without a view
      migration fails there.

  `IxwayWeb.RequestOutcome` presents the same four kinds on a page. A status
  outside the four stored tokens has no outcome: `nil` here, `NULL` in the
  view, and a row no outcome clause selects.

  Every clause names `status` directly, so a filter on an outcome can narrow
  through the `(status, requested_at)` index the ledger already has; the
  refusal test is then a filter on the rows that index returns.
  """

  import Ecto.Query

  alias Ixway.Gateway.Refusal

  @error_statuses ~w(upstream_error gateway_error)
  @outcomes ~w(ok failed refused cancelled)
  @statuses ~w(ok upstream_error gateway_error client_cancelled)

  @typedoc "A request's outcome, as the query surface and the dashboards spell it."
  @type t :: String.t()

  @doc "The error-rate numerator on a recorded or newly settled request."
  @spec gateway_failure?(status :: String.t() | nil, http_status :: integer() | nil) :: boolean()
  def gateway_failure?(status, http_status), do: status in @error_statuses or http_status == 429

  @doc false
  @spec failure_clause(
          binding :: atom(),
          field :: :gateway_failure,
          operator :: :eq | :neq | :exists,
          value :: boolean()
        ) :: Ecto.Query.dynamic_expr()
  def failure_clause(binding, :gateway_failure, :eq, value) do
    dynamic(
      [{^binding, r}],
      (r.status in ^@error_statuses or (not is_nil(r.http_status) and r.http_status == 429)) ==
        ^value
    )
  end

  def failure_clause(binding, :gateway_failure, :neq, value),
    do: failure_clause(binding, :gateway_failure, :eq, !value)

  def failure_clause(_binding, :gateway_failure, :exists, value), do: dynamic(^value)

  @doc "Every outcome, in the order a filter offers them."
  @spec values() :: [t()]
  def values, do: @outcomes

  @doc ~S"""
  The outcome of a recorded request with `status` and `error`, or `nil` for
  a status the ledger does not store.

      iex> Ixway.Observe.RequestOutcome.of("gateway_error", %{"dimension" => "budget"})
      "refused"
      iex> Ixway.Observe.RequestOutcome.of("gateway_error", %{"message" => "no backend"})
      "failed"
      iex> Ixway.Observe.RequestOutcome.of("client_cancelled", nil)
      "cancelled"
  """
  @spec of(status :: String.t() | nil, error :: map() | nil) :: t() | nil
  def of("ok", _error), do: "ok"
  def of("upstream_error", _error), do: "failed"
  def of("client_cancelled", _error), do: "cancelled"

  def of("gateway_error", error),
    do: if(Refusal.refused?("gateway_error", error), do: "refused", else: "failed")

  def of(_status, _error), do: nil

  @doc """
  The `outcome` filter over the `gateway_requests` rows of a named binding,
  for `Ixway.Query.Bindings`: receives `(binding, :outcome, op, value)` and
  handles every operator an enum field admits.

  A negative operator excludes a row with no outcome, as SQL's `<>` does and
  as `Ixway.Query.Filter.matches?/2` does in memory. The positive clauses are
  two-valued — false, not unknown, for a status the ledger never writes — so
  only a `not` around a compound could tell the difference, over a row that
  cannot be recorded; a URL carries no compound, and the parser folds a `not`
  over a leaf into the operators above.
  """
  @spec clause(binding :: atom(), field :: :outcome, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def clause(binding, :outcome, :eq, outcome), do: any_of(binding, [outcome])
  def clause(binding, :outcome, :in, outcomes), do: any_of(binding, outcomes)

  def clause(binding, :outcome, :neq, outcome),
    do: dynamic(^known(binding) and not (^any_of(binding, [outcome])))

  def clause(binding, :outcome, :nin, outcomes),
    do: dynamic(^known(binding) and not (^any_of(binding, outcomes)))

  def clause(binding, :outcome, :exists, true), do: known(binding)
  def clause(binding, :outcome, :exists, false), do: dynamic(not (^known(binding)))

  defp any_of(binding, outcomes) do
    outcomes
    |> Enum.uniq()
    |> Enum.map(&condition(binding, &1))
    |> Enum.reduce(dynamic(false), fn condition, acc -> dynamic(^acc or ^condition) end)
  end

  defp known(binding), do: dynamic([{^binding, r}], r.status in ^@statuses)

  defp condition(binding, "ok"), do: dynamic([{^binding, r}], r.status == "ok")

  defp condition(binding, "cancelled"),
    do: dynamic([{^binding, r}], r.status == "client_cancelled")

  defp condition(binding, "refused"),
    do: dynamic([{^binding, r}], r.status == "gateway_error" and ^refusal(binding))

  defp condition(binding, "failed") do
    dynamic(
      [{^binding, r}],
      r.status == "upstream_error" or (r.status == "gateway_error" and not (^refusal(binding)))
    )
  end

  defp condition(_binding, _unknown), do: dynamic(false)

  # Never null, so `not` over it is a plain negation: a row with no error, or
  # an error naming no dimension, is not a refusal rather than an unknown.
  defp refusal(binding) do
    dimensions = Refusal.dimensions()

    dynamic(
      [{^binding, r}],
      fragment("coalesce((?->>'dimension') = ANY(?), false)", r.error, ^dimensions)
    )
  end
end
