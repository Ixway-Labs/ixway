defmodule Ixway.Repo.Migrations.WidenRequestClassCheck do
  use Ecto.Migration

  # ADR-0030: the classifier gains `ixway_extraction` — traffic through a
  # `role: extraction` virtual key, excluded from threads and from extraction
  # eligibility. The check keeps enforcing that the class column only ever
  # holds classes the classifier can produce.
  @up """
  request_class IS NULL OR request_class IN
    ('subagent', 'compaction', 'utility', 'main', 'ixway_extraction')
  """

  @down """
  request_class IS NULL OR request_class IN
    ('subagent', 'compaction', 'utility', 'main')
  """

  def up do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)
    create constraint(:gateway_requests, :gateway_requests_request_class_known, check: @up)
  end

  def down do
    drop constraint(:gateway_requests, :gateway_requests_request_class_known)
    create constraint(:gateway_requests, :gateway_requests_request_class_known, check: @down)
  end
end
