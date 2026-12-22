defmodule Ixway.Repo.Migrations.ConsolidateEfficiencyIssues do
  use Ecto.Migration

  def up do
    create table(:efficiency_issues, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :type_id, :text, null: false
      add :recommendation_key, :text, null: false
      add :scope_kind, :text, null: false
      add :scope_subject_id, :binary_id, null: false
      add :review_state, :text
      add :review_revision, :integer, null: false, default: 0
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(
             :efficiency_issues,
             [:project_id, :type_id, :recommendation_key, :scope_kind, :scope_subject_id],
             name: :efficiency_issue_identity
           )

    create constraint(:efficiency_issues, :efficiency_issue_scope,
             check:
               "scope_kind IN ('project', 'individual') AND (scope_kind != 'project' OR scope_subject_id = project_id)"
           )

    create constraint(:efficiency_issues, :efficiency_issue_state,
             check:
               "review_state IS NULL OR review_state IN ('open', 'reviewed', 'dismissed', 'resolved')"
           )

    alter table(:efficiency_findings) do
      add :issue_id, references(:efficiency_issues, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:efficiency_findings, [:issue_id])

    create table(:efficiency_issue_reviews, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :issue_id, references(:efficiency_issues, type: :binary_id, on_delete: :delete_all),
        null: false

      add :revision, :integer, null: false
      add :actor_id, :binary_id
      add :status, :text, null: false
      add :rationale, :text
      add :remediation_ref, :text
      add :evidence_revision, :text, null: false
      add :supporting_finding_ids, {:array, :binary_id}, null: false
      add :supporting_occurrence_ids, {:array, :binary_id}, null: false
      add :redacted_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:efficiency_issue_reviews, [:issue_id, :revision])

    execute """
    INSERT INTO efficiency_issues (id, project_id, type_id, recommendation_key, scope_kind, scope_subject_id, review_revision, inserted_at, updated_at)
    SELECT gen_random_uuid(), f.project_id, f.type_id, 'review_tool_result_retention.v1',
      CASE WHEN k.custody_kind = 'personal' THEN 'individual' ELSE 'project' END,
      CASE WHEN k.custody_kind = 'personal' THEN k.owner_user_id ELSE f.project_id END,
      0, now(), now()
    FROM efficiency_findings f JOIN virtual_keys k ON k.id = f.virtual_key_id AND k.project_id = f.project_id
    WHERE f.type_id = 'ixway.tool_result_replay' AND (k.custody_kind IN ('service','system') OR (k.custody_kind = 'personal' AND k.owner_user_id IS NOT NULL))
    GROUP BY f.project_id, f.type_id, k.custody_kind = 'personal', CASE WHEN k.custody_kind = 'personal' THEN k.owner_user_id ELSE f.project_id END
    ON CONFLICT DO NOTHING
    """

    execute """
    UPDATE efficiency_findings f SET issue_id = i.id
    FROM virtual_keys k, efficiency_issues i
    WHERE k.id = f.virtual_key_id AND k.project_id = f.project_id AND i.project_id = f.project_id AND i.type_id = f.type_id
      AND i.scope_kind = CASE WHEN k.custody_kind = 'personal' THEN 'individual' ELSE 'project' END
      AND i.scope_subject_id = CASE WHEN k.custody_kind = 'personal' THEN k.owner_user_id ELSE f.project_id END
      AND k.custody_kind IN ('personal','service','system')
    """
  end

  def down do
    drop table(:efficiency_issue_reviews)
    alter table(:efficiency_findings), do: remove(:issue_id)
    drop table(:efficiency_issues)
  end
end
