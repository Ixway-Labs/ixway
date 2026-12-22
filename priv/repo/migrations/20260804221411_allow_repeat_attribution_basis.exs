defmodule Ixway.Repo.Migrations.AllowRepeatAttributionBasis do
  @moduledoc """
  `token_attributions.basis` allowed `repeat` from the day the table shipped;
  the mirroring constraint on `gateway_requests.attribution_basis` did not,
  because the repeat rule was specified and never implemented. The span
  column has to accept every basis its rows can carry, or the summary and the
  rows disagree about what happened.
  """

  use Ecto.Migration

  def up do
    drop constraint(:gateway_requests, :gateway_requests_attribution_basis_known)

    create constraint(:gateway_requests, :gateway_requests_attribution_basis_known,
             check:
               "attribution_basis IS NULL OR attribution_basis IN ('delta', 'full', 'repeat')"
           )
  end

  def down do
    drop constraint(:gateway_requests, :gateway_requests_attribution_basis_known)

    create constraint(:gateway_requests, :gateway_requests_attribution_basis_known,
             check: "attribution_basis IS NULL OR attribution_basis IN ('delta', 'full')"
           )
  end
end
