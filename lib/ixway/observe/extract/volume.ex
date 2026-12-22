defmodule Ixway.Observe.Extract.Volume do
  @moduledoc """
  How much labeling this gateway has done lately, and what that volume
  would cost on another model: the figure Settings › Intelligence shows
  beside a labeling model heavier than the light class.

  Only labeling that went through this gateway is counted: requests settled
  as `ixway_extraction` (the labeler) or `ixway_classification` (the ladder's
  escalation). A direct provider's labeling never reaches the ledger, so a
  deployment that labels directly has no history here, and the estimate says
  so rather than guessing.

  The estimate is volume times the candidate's price from the loaded price
  table (`Ixway.Pricing.Table`), the rates ixway itself would bill at; a
  model with no input or output rate has no estimate. Off the request path:
  one aggregate read, run when the page renders.
  """

  import Ecto.Query

  alias Ixway.Observe.RequestRecord
  alias Ixway.Pricing.Table
  alias Ixway.Repo

  @classes ~w(ixway_extraction ixway_classification)
  @window_days 7

  @type volume :: %{
          requests: non_neg_integer(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          days: pos_integer()
        }

  @doc "Labeling requests and tokens over the last #{@window_days} days."
  @spec recent() :: volume()
  def recent do
    since = DateTime.add(DateTime.utc_now(), -@window_days, :day)

    {requests, input, output} =
      Repo.one(
        from r in RequestRecord,
          where: r.request_class in @classes and r.requested_at >= ^since,
          select: {
            count(r.id),
            coalesce(sum(fragment("(?->>'input_tokens')::bigint", r.usage)), 0),
            coalesce(sum(fragment("(?->>'output_tokens')::bigint", r.usage)), 0)
          }
      )

    %{
      requests: requests,
      input_tokens: to_integer(input),
      output_tokens: to_integer(output),
      days: @window_days
    }
  end

  @doc """
  The monthly cost of `volume` priced at `model`'s input and output rates,
  as `{:ok, usd}`, or why there is no estimate.
  """
  @spec monthly_estimate(volume :: volume(), model :: String.t()) ::
          {:ok, Decimal.t()} | {:error, :no_history | :unpriced}
  def monthly_estimate(%{requests: 0}, _model), do: {:error, :no_history}

  def monthly_estimate(volume, model) do
    now = DateTime.utc_now()

    with {:ok, input} <- rate(model, "input", now),
         {:ok, output} <- rate(model, "output", now) do
      week =
        Decimal.add(
          Decimal.mult(input, Decimal.div(volume.input_tokens, 1_000_000)),
          Decimal.mult(output, Decimal.div(volume.output_tokens, 1_000_000))
        )

      {:ok, week |> Decimal.mult(30) |> Decimal.div(volume.days) |> Decimal.round(2)}
    end
  end

  defp rate(model, meter, at) do
    case Table.resolve(model, meter, at) do
      {:ok, %{usd_per_million: rate}} -> {:ok, rate}
      _unpriced -> {:error, :unpriced}
    end
  end

  defp to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  defp to_integer(value) when is_integer(value), do: value
end
