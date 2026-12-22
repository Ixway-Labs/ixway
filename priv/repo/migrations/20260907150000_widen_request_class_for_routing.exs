defmodule Ixway.Repo.Migrations.WidenRequestClassForRouting do
  use Ecto.Migration

  @moduledoc """
  ADR-0089: the classifier strategy's judge call is the fourth `role:` value
  (`routing`) and settles as `ixway_routing` — a ledger row like any other, so
  its spend is visible and nets before any saving is computed (ADR-0081
  decision 9). Widening the class check is what lets that row exist.
  """

  def up do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)

    create constraint(:gateway_requests, :gateway_requests_request_class_known,
             check: """
             request_class IS NULL OR request_class IN
               ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction',
                'ixway_classification', 'ixway_ask', 'ixway_routing')
             """
           )
  end

  def down do
    # Once a routing judge has settled, restoring the former constraint would
    # either reject its `ixway_routing` rows or require a destructive rewrite
    # of billing history. Keep the schema forward on rollback; rolling back
    # the application still makes the new value inert.
    raise """
    WidenRequestClassForRouting is irreversible after deployment: gateway_requests may contain
    request_class = 'ixway_routing'. Keep the widened constraint while rolling the application
    back, or remove/repair those rows in an explicitly approved maintenance operation first.
    """
  end
end
