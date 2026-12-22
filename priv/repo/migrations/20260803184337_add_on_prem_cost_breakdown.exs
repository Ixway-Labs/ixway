defmodule Ixway.Repo.Migrations.AddOnPremCostBreakdown do
  use Ecto.Migration

  # On-prem cost is three numbers, not one: marginal power, the same plus
  # capital and idle draw spread over *observed* utilization, and the
  # same at saturation. They differ by a large, visible factor on owned
  # mostly-idle hardware, and collapsing them to a single figure is how a cost
  # report ends up either flattering or damning self-hosting by an order of
  # magnitude.
  #
  # `cost_usd` keeps the headline number and `cost_basis` says which of the
  # three it is, so a row is never ambiguous about what it is asserting.
  # `cost_breakdown` keeps all three plus the utilization they were derived
  # from, because a cost you cannot re-derive is a cost nobody can audit.
  def change do
    alter table(:gateway_requests) do
      add :cost_basis, :string
      add :cost_breakdown, :map
    end
  end
end
