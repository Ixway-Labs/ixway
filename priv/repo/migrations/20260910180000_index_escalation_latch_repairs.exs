defmodule Ixway.Repo.Migrations.IndexEscalationLatchRepairs do
  use Ecto.Migration

  def change do
    create index(:escalation_judgments, [:updated_at, :id],
             where: "verdict = 'escalate' AND source = 'live'",
             name: :escalation_live_latch_repairs
           )

    create index(:escalation_judgments, [:id],
             where: "verdict = 'escalate' AND source = 'live'",
             name: :escalation_live_latch_cycle
           )
  end
end
