defmodule Ixway.Repo.Migrations.AddOptimizationDecisionFields do
  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      # Ixway-caused pre-flight embedding/inference cost. NULL means no such
      # call; zero means an exact hit avoided inference.
      add :optimization_cost_micro, :bigint
      add :economic_admission, :map
    end
  end
end
