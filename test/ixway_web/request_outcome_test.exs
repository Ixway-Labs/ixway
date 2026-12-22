defmodule IxwayWeb.RequestOutcomeTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Refusal
  alias IxwayWeb.{DashboardComponents, RequestOutcome}

  doctest RequestOutcome

  describe "describe/2" do
    test "stored status tokens read as words, each with a meaning" do
      for {status, label, class} <- [
            {"ok", "OK", "badge-success ix-badge ix-badge-ok"},
            {"upstream_error", "Backend error", "badge-error ix-badge ix-badge-err"},
            {"gateway_error", "Gateway error", "badge-error ix-badge ix-badge-err"},
            {"client_cancelled", "Cancelled", "badge-warning ix-badge ix-badge-neutral"}
          ] do
        outcome = RequestOutcome.describe(status, nil)
        assert outcome.label == label
        assert outcome.class == class
        assert is_binary(outcome.gloss) and outcome.gloss != ""
      end
    end

    test "a status it has never seen is humanized, not printed raw" do
      assert %{label: "Some new status", class: "badge-ghost ix-badge ix-badge-neutral"} =
               RequestOutcome.describe("some_new_status", nil)
    end

    test "a gateway error naming a limit is a refusal, in amber, with the limit" do
      for {dimension, detail} <- [
            {"rpm", "RPM limit"},
            {"tpm", "TPM limit"},
            {"budget", "budget"}
          ] do
        outcome = RequestOutcome.describe("gateway_error", %{"dimension" => dimension})
        assert outcome.kind == :refused
        assert outcome.label == "Refused"
        assert outcome.detail == detail
        assert outcome.class == "badge-warning ix-badge ix-badge-warn"
        assert outcome.gloss =~ "Refused by this gateway"
      end
    end

    test "only a gateway error can be a refusal, and only for a limit it knows" do
      assert RequestOutcome.describe("upstream_error", %{"dimension" => "rpm"}).kind == :failed
      assert RequestOutcome.describe("gateway_error", %{"dimension" => "other"}).kind == :failed
      assert RequestOutcome.describe("gateway_error", %{"message" => "x"}).kind == :failed
    end

    test "a budget refusal's meaning follows its cause" do
      would =
        RequestOutcome.describe("gateway_error", %{
          "dimension" => "budget",
          "cause" => "would_exceed"
        })

      reached =
        RequestOutcome.describe("gateway_error", %{"dimension" => "budget", "cause" => "reached"})

      assert would.gloss =~ "worst case"
      assert reached.gloss =~ "has reached its budget"
    end
  end

  describe "agreement with the core refusal predicate" do
    # The rollups count refusals by `Refusal.refused?/2`; the pages present
    # them through this module. If the two drift, Overview's "refused by
    # policy" count stops matching the badges the reader drills into.
    test "every refusal dimension is presented as a refusal, with its own name" do
      for dimension <- Refusal.dimensions() do
        error = %{"dimension" => dimension}
        outcome = RequestOutcome.describe("gateway_error", error)

        assert Refusal.refused?("gateway_error", error)
        assert outcome.kind == :refused, "#{dimension} is not presented as refused"
        assert RequestOutcome.refused?(%{status: "gateway_error", error: error})
        refute outcome.detail == "limit set on the key", "#{dimension} has no name of its own"
      end
    end

    test "rows the predicate does not call refusals are not presented as refusals" do
      for {status, error} <- [
            {"gateway_error", nil},
            {"gateway_error", %{"dimension" => "other"}},
            {"gateway_error", %{"message" => "no backend"}},
            {"upstream_error", %{"dimension" => "rpm"}},
            {"client_cancelled", %{"dimension" => "budget"}},
            {"ok", nil}
          ] do
        refute Refusal.refused?(status, error)
        refute RequestOutcome.describe(status, error).kind == :refused
        refute RequestOutcome.refused?(%{status: status, error: error})
      end
    end
  end

  describe "explanation/1" do
    test "names the limit, the key and, for a per-minute limit, the minute" do
      row = %{
        status: "gateway_error",
        error: %{"dimension" => "rpm", "key" => "laptop"},
        requested_at: ~U[2026-09-25 12:04:31Z]
      }

      assert RequestOutcome.explanation(row) ==
               ~s(Refused by this gateway: RPM limit for key "laptop", minute 12:04 UTC. ) <>
                 "Nothing was sent to a backend."
    end

    test "is nil for anything that was not refused" do
      assert RequestOutcome.explanation(%{status: "gateway_error", error: nil}) == nil
      assert RequestOutcome.explanation(%{status: "ok"}) == nil
    end
  end

  test "client_message/1 returns what the client was told, only for a refusal" do
    refused = %{status: "gateway_error", error: %{"dimension" => "budget", "message" => "told"}}
    failed = %{status: "gateway_error", error: %{"message" => "all candidate backends failed"}}

    assert RequestOutcome.client_message(refused) == "told"
    assert RequestOutcome.client_message(failed) == nil
  end

  describe "status_badge" do
    test "renders a refusal as a warning with its status and limit" do
      html =
        render_component(&DashboardComponents.status_badge/1,
          id: "s",
          status: "gateway_error",
          http_status: 429,
          error: %{"type" => "rate_limit_error", "dimension" => "rpm"}
        )

      badge = html |> LazyHTML.from_fragment() |> LazyHTML.query("#s")
      assert LazyHTML.attribute(badge, "class") |> hd() =~ "badge-warning"
      refute LazyHTML.attribute(badge, "class") |> hd() =~ "badge-error"
      assert LazyHTML.attribute(badge, "title") |> hd() =~ "Refused by this gateway"

      text = LazyHTML.text(badge)
      assert text =~ "Refused"
      assert text =~ "429"
      assert text =~ "RPM limit"
    end

    test "renders a stored token as its reader-facing label with a gloss" do
      html =
        render_component(&DashboardComponents.status_badge/1,
          id: "s",
          status: "upstream_error",
          http_status: 502
        )

      badge = html |> LazyHTML.from_fragment() |> LazyHTML.query("#s")
      assert LazyHTML.text(badge) =~ "Backend error"
      refute html =~ "upstream_error"
      assert LazyHTML.attribute(badge, "title") |> hd() =~ "backend answered with an error"
    end
  end
end
