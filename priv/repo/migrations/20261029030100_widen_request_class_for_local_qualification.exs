defmodule Ixway.Repo.Migrations.WidenRequestClassForLocalQualification do
  use Ecto.Migration

  @old "request_class IN ('main','subagent','compaction','utility','ixway_extraction','ixway_classification','ixway_ask','ixway_routing')"
  @new "request_class IN ('main','subagent','compaction','utility','ixway_extraction','ixway_classification','ixway_ask','ixway_routing','ixway_qualification')"
  def up do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)
    create constraint(:gateway_requests, :gateway_requests_request_class_known, check: @new)
  end

  def down do
    execute """
    DO $$ BEGIN
      IF EXISTS (SELECT 1 FROM gateway_requests WHERE request_class = 'ixway_qualification') THEN
        RAISE EXCEPTION 'Local qualification ledger rows require the widened request class; restore a qualified snapshot instead of rewriting ledger history';
      END IF;
    END $$;
    """

    drop constraint(:gateway_requests, :gateway_requests_request_class_known)
    create constraint(:gateway_requests, :gateway_requests_request_class_known, check: @old)
  end
end
