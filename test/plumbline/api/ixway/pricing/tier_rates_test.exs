defmodule Plumbline.Api.Ixway.Pricing.TierRatesTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Pricing.TierRates do
    @type t() :: %{required(String.t()) => Ixway.Pricing.TierRates.Tier.t()}
    @function build: 1
    @spec build(line_items :: [map()] | nil, usage :: map() | nil) :: t()
    @spec cache_read_ratio(tiers :: t()) :: {:ok, Decimal.t()} | :unknown
  end
end
