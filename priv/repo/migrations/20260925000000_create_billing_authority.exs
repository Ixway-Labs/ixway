defmodule Ixway.Repo.Migrations.CreateBillingAuthority do
  use Ecto.Migration

  def up do
    create table(:billing_documents, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :scope_id, references(:projects, type: :binary_id, on_delete: :restrict), null: false
      add :kind, :text, null: false
      add :subject, :text, null: false
      add :body, :map, null: false
      add :revision, :text, null: false
      add :state, :text, null: false, default: "proposed"
      add :proposed_by, :text, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:billing_documents, [:scope_id, :kind, :state])

    create unique_index(:billing_documents, [:scope_id, :kind, :subject],
             where: "state = 'active'",
             name: :billing_one_active_subject
           )

    create constraint(:billing_documents, :billing_document_kind,
             check: "kind IN ('tariff', 'agreement', 'statement', 'adjustment')"
           )

    create constraint(:billing_documents, :billing_document_state,
             check: "state IN ('proposed', 'approved', 'active', 'retired')"
           )

    create table(:billing_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :document_id, references(:billing_documents, type: :binary_id, on_delete: :restrict),
        null: false

      add :action, :text, null: false
      add :actor, :text, null: false
      add :authority_mode, :text, null: false
      add :revision, :text, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:billing_events, [:document_id, :action])

    create constraint(:billing_events, :billing_event_action,
             check: "action IN ('customer_approve', 'platform_approve', 'activate', 'retire')"
           )

    execute """
    CREATE FUNCTION ixway_immutable_billing_document() RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'INSERT' THEN
        IF NEW.state <> 'proposed' THEN RAISE EXCEPTION 'billing documents must be proposed'; END IF;
        RETURN NEW;
      END IF;
      IF TG_OP = 'DELETE' OR (to_jsonb(NEW) - 'state') IS DISTINCT FROM (to_jsonb(OLD) - 'state') THEN
        RAISE EXCEPTION 'billing documents are immutable';
      END IF;
      IF NOT ((OLD.state = 'proposed' AND NEW.state = 'approved') OR
              (OLD.state = 'approved' AND NEW.state = 'active') OR
              (OLD.state IN ('proposed', 'approved', 'active') AND NEW.state = 'retired')) THEN
        RAISE EXCEPTION 'invalid billing document transition';
      END IF;
      IF NEW.state = 'approved' AND
        (SELECT count(*) FROM billing_events WHERE document_id = NEW.id AND revision = NEW.revision
          AND action IN ('customer_approve', 'platform_approve')) <> 2 THEN
        RAISE EXCEPTION 'billing approvals required';
      END IF;
      IF NEW.state IN ('active', 'retired') AND NOT EXISTS
        (SELECT 1 FROM billing_events WHERE document_id = NEW.id AND revision = NEW.revision
          AND action = CASE NEW.state WHEN 'active' THEN 'activate' ELSE 'retire' END) THEN
        RAISE EXCEPTION 'billing transition event required';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """

    execute "CREATE TRIGGER immutable_billing_document BEFORE INSERT OR UPDATE OR DELETE ON billing_documents FOR EACH ROW EXECUTE FUNCTION ixway_immutable_billing_document()"

    execute """
    CREATE FUNCTION ixway_immutable_billing_event() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'billing events are immutable';
    END;
    $$ LANGUAGE plpgsql;
    """

    execute "CREATE TRIGGER immutable_billing_event BEFORE UPDATE OR DELETE ON billing_events FOR EACH ROW EXECUTE FUNCTION ixway_immutable_billing_event()"
  end

  def down do
    drop table(:billing_events)
    drop table(:billing_documents)
    execute "DROP FUNCTION ixway_immutable_billing_event()"
    execute "DROP FUNCTION ixway_immutable_billing_document()"
  end
end
