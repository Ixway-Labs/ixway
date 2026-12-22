defmodule IxwayWeb.InstanceExpertTest do
  @moduledoc """
  ADR-0252 decision 2 on a standalone installation: the deployment tuning a
  managed host would hide sits under Instance's Expert section, and the
  limits a hosted customer would see stay on the page itself.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup :register_and_log_in_owner

  test "deployment tuning sits under Expert; the limits stay above it", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=system")

    assert has_element?(view, "#instance-expert-system #setting-jobs-default_concurrency")
    assert has_element?(view, "#instance-expert-system #setting-observe-batch_size")

    assert has_element?(
             view,
             "#instance-expert-system #setting-gateway-max_settlement_copy_bytes"
           )

    assert has_element?(view, "#setting-gateway-max_body_bytes")
    refute has_element?(view, "#instance-expert-system #setting-gateway-max_body_bytes")
    refute has_element?(view, "#setting-gateway-max_body_bytes .ix-tag", "managed by your host")
  end

  test "integrations put export destinations under Expert and keep the sender address", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/instance?tab=integrations")

    assert has_element?(view, "#instance-expert-integrations #setting-metrics-otlp_endpoint")
    assert has_element?(view, "#setting-mailer-from")
    refute has_element?(view, "#instance-expert-integrations #setting-mailer-from")
  end
end
