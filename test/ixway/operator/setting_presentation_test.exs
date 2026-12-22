defmodule Ixway.Operator.SettingPresentationTest do
  use ExUnit.Case, async: false

  alias Ixway.Operator.SettingPresentation, as: Review

  test "the two missing-price policies distinguish a declared zero from an API estimate and an unknown" do
    for key <- ~w(pricing.local_tokens pricing.subscription_requests) do
      zero = Review.consequence(key, "zero")
      assert zero =~ "$0.00 by policy"
      assert zero =~ "settled requests keep their price"

      estimated = Review.consequence(key, "api_equivalent")
      assert estimated =~ "estimated API equivalent"
      assert estimated =~ "key budgets"
      assert estimated =~ "no catalogue rate"
      assert estimated =~ "unpriced"
      assert Review.consequence(key, "unpriced") =~ "never as $0.00"
      assert Review.consequence(key, nil) =~ "default"
    end
  end

  test "capture policy review distinguishes changing defaults from deleting historical data" do
    assert Review.consequence("gateway.raw_capture", true) =~ "not opted out"
    assert Review.consequence("gateway.raw_capture", false) =~ "already stored stay"

    for value <- ~w(on off) do
      assert Review.consequence("gateway.new_key_capture", value) =~ "Existing keys keep"
    end

    for {key, subject} <- [
          {"retention.ledger_days", "Billing history"},
          {"retention.forget_content_days", "Block text"},
          {"retention.raw_capture_days", "Raw bodies"}
        ] do
      change = Review.consequence(key, 27)
      assert change =~ subject
      assert change =~ "27 days"
      assert Review.consequence(key, nil) =~ "without a limit"
    end

    assert Review.consequence("audit.retention_days", 31) =~
             "initial bootstrap marker is retained"
  end

  test "operator approval surfaces revocation and the effective time of access changes" do
    assert Review.consequence("security.control_mcp_oauth_enabled", true) =~
             "new connector sign-ins"

    assert Review.consequence("security.control_mcp_oauth_enabled", false) =~ "revoked"
    timeout = Review.consequence("security.browser_session_idle_minutes", 30)
    assert timeout =~ "as soon as you save"
    assert timeout =~ "next sign-in"
    assert Review.consequence("security.require_mfa_for_all_roles", true) =~ "Every role"
    assert Review.consequence("security.require_mfa_for_all_roles", false) =~ "authority-role"
    assert Review.consequence("security.require_mfa_for_authority_roles", false) =~ "password"
  end

  test "review distinguishes live compression state and access to shortened results" do
    assert Review.consequence("shaping.enabled", false) =~ "misses its prompt cache once"
    assert Review.consequence("shaping.retrieval", true) =~ "readable by the key"
    assert Review.consequence("shaping.retrieval", false) =~ "stop redeeming"
    assert Review.consequence("shaping.families", []) =~ "live sessions keep"
  end

  test "automatic batches, explicit settings and resets use distinct review values" do
    batch = %{key: "routing.batches_enabled", source: :default, value: true}
    automatic = Review.before_text(batch)
    assert automatic =~ "Automatic"
    assert Review.after_text(batch, :reset) == automatic
    assert Review.before_text(%{batch | source: :stored}) == "On for all backends"
    assert Review.after_text(batch, false) == "Off"

    assert Review.after_text(%{control: %{}}, :infinity) == "No limit"
    assert Review.after_text(%{control: %{control: :money}}, 2.5) == "$2.5"
    assert Review.after_text(%{control: %{}}, ["a", "b"]) == "a, b"
    assert Review.value_text(%{}, %{"unknown" => true}) == "—"
  end
end
