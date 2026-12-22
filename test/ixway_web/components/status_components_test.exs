defmodule IxwayWeb.StatusComponentsTest do
  @moduledoc """
  Status, lifecycle and location as three separate presentations: the status
  badge in each entity's vocabulary (glyph class and word, colour by outcome
  only), the neutral chip, the local/cloud chip and "Last request failed" as
  a fact. Every assertion reads the rendered markup.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias IxwayWeb.{DashboardComponents, StatusVocabulary}

  doctest IxwayWeb.StatusVocabulary

  defp doc(fun, assigns), do: fun |> render_component(assigns) |> LazyHTML.from_fragment()
  defp text(doc), do: doc |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  defp attr(doc, selector, name), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp badge(assigns), do: doc(&DashboardComponents.status_badge/1, assigns)

  defp classes(doc),
    do: doc |> attr("span[data-outcome]", "class") |> List.first() |> String.split()

  describe "status_badge/1, request outcome (the default)" do
    test "keeps the request words, colours and data-outcome" do
      ok = badge(status: "ok", http_status: 200)
      assert text(ok) == "OK · 200"
      assert attr(ok, "span", "data-outcome") |> List.first() == "ok"
      assert "ix-badge-ok" in classes(ok)

      refused = badge(status: "gateway_error", http_status: 429, error: %{"dimension" => "rpm"})
      assert text(refused) == "Refused · 429 · RPM limit"
      assert "ix-badge-warn" in classes(refused)

      assert text(badge(status: "upstream_error")) == "Backend error"
      assert "ix-badge-err" in classes(badge(status: "upstream_error"))
    end
  end

  describe "status_badge/1, backend health" do
    test "healthy, degraded and failing each carry their word and outcome colour" do
      for {value, word, glyph} <- [
            {"healthy", "Healthy", "ix-badge-ok"},
            {"degraded", "Degraded", "ix-badge-warn"},
            {"failing", "Failing", "ix-badge-err"}
          ] do
        doc = badge(kind: :backend_health, status: value)
        assert text(doc) == word
        assert glyph in classes(doc)
        assert attr(doc, "span", "data-status") == [value]
        assert attr(doc, "span", "data-kind") == ["backend_health"]
      end
    end

    test "the performance panel's \"no traffic\" is neutral, and a detail follows a dot" do
      none = badge(kind: :backend_health, status: "no traffic")
      assert text(none) == "No traffic"
      assert "ix-badge-neutral" in classes(none)

      assert text(badge(kind: :backend_health, status: :failing, detail: "12.3% errors")) ==
               "Failing · 12.3% errors"
    end
  end

  describe "status_badge/1, run outcome" do
    test "span codes and words: ok, error and not set" do
      assert text(badge(kind: :run, status: 1)) == "OK"
      assert "ix-badge-ok" in classes(badge(kind: :run, status: 1))
      assert text(badge(kind: :run, status: 2)) == "Error"
      assert "ix-badge-err" in classes(badge(kind: :run, status: "error"))
      assert text(badge(kind: :run, status: 0)) == "Not set"
      assert text(badge(kind: :run, status: nil)) == "Not set"
      assert "ix-badge-neutral" in classes(badge(kind: :run, status: 0))
    end
  end

  describe "status_badge/1, job and queue state" do
    test "in flight, ok, consequence, failure and waiting states" do
      cases = [
        {"running", "Running", "ix-badge-info"},
        {"executing", "Running", "ix-badge-info"},
        {"completed", "Completed", "ix-badge-ok"},
        {"retryable", "Retry scheduled", "ix-badge-warn"},
        {"expired", "Expired", "ix-badge-warn"},
        {"failed", "Failed", "ix-badge-err"},
        {"discarded", "Retries exhausted", "ix-badge-err"},
        {"interrupted", "Interrupted", "ix-badge-err"},
        {"pending", "Pending", "ix-badge-neutral"},
        {"scheduled", "Scheduled", "ix-badge-neutral"},
        {"cancelled", "Cancelled", "ix-badge-neutral"}
      ]

      for {value, word, glyph} <- cases do
        doc = badge(kind: :job, status: value)
        assert text(doc) == word, "#{value} read #{text(doc)}"
        assert glyph in classes(doc), "#{value} painted #{inspect(classes(doc))}"
      end
    end
  end

  describe "status_badge/1, billing document state" do
    test "the state is a badge" do
      assert text(badge(kind: :document, status: "proposed")) == "Proposed"
      assert "ix-badge-info" in classes(badge(kind: :document, status: "approved"))
      assert text(badge(kind: :document, status: "active")) == "Active"
      assert "ix-badge-ok" in classes(badge(kind: :document, status: "active"))
      assert "ix-badge-neutral" in classes(badge(kind: :document, status: "retired"))
    end
  end

  describe "status_badge/1, connection and routing attempt" do
    test "a provider connection's state" do
      assert text(badge(kind: :connection, status: :reauth)) == "Sign-in needed"
      assert "ix-badge-err" in classes(badge(kind: :connection, status: :reauth))
      assert text(badge(kind: :connection, status: :admission_closed)) == "Admission closed"
      assert "ix-badge-neutral" in classes(badge(kind: :connection, status: :draining))
    end

    test "an attempt's outcome, from its kind or its whole map" do
      relayed = badge(kind: :attempt, status: %{"kind" => "relayed"})
      assert text(relayed) == "Relayed"
      assert "ix-badge-ok" in classes(relayed)

      diverted =
        badge(kind: :attempt, status: %{"kind" => "diverted", "inflight" => 4, "limit" => 4})

      assert text(diverted) == "Diverted"
      assert "ix-badge-warn" in classes(diverted)
      assert attr(diverted, "span", "title") |> List.first() =~ "4/4"

      assert "ix-badge-err" in classes(badge(kind: :attempt, status: "connect_error"))
      assert text(badge(kind: :attempt, status: nil)) == "Not recorded"
    end
  end

  describe "status_badge/1, unknown values" do
    test "an unknown word is neutral and humanised; nil is a dash; nothing raises" do
      for kind <- StatusVocabulary.kinds() -- [:request, :attempt, :run] do
        odd = badge(kind: kind, status: "on_hold")
        assert text(odd) == "On hold"
        assert "ix-badge-neutral" in classes(odd)
        assert "badge-ghost" in classes(odd)

        assert text(badge(kind: kind, status: nil)) == "—"
      end

      assert text(badge(kind: :run, status: 7)) == "7"
      assert text(badge(kind: :attempt, status: "brand_new")) == "Brand new"
    end
  end

  describe "chip/1" do
    test "humanises a lifecycle token, keeps it raw, and is never a status colour" do
      doc = doc(&DashboardComponents.chip/1, value: :admission_closed)
      assert text(doc) == "Admission closed"
      assert attr(doc, "[data-chip]", "data-value") == ["admission_closed"]
      classes = doc |> attr("[data-chip]", "class") |> List.first() |> String.split()
      assert "badge-ghost" in classes
      refute Enum.any?(classes, &String.starts_with?(&1, "ix-badge"))
      refute Enum.any?(classes, &(&1 in ~w(badge-success badge-warning badge-error badge-info)))
    end

    test "nil is a dash; an inner block is shown as written" do
      assert text(doc(&DashboardComponents.chip/1, value: nil)) == "—"

      assigns = %{}

      html =
        rendered_to_string(~H"""
        <DashboardComponents.chip value="openrouter">via openrouter</DashboardComponents.chip>
        """)

      assert html |> LazyHTML.from_fragment() |> text() == "via openrouter"
    end
  end

  describe "route_chip/1" do
    test "local and cloud carry their reserved colour class and a word" do
      local = doc(&DashboardComponents.route_chip/1, side: :local)
      assert text(local) == "Local"
      assert attr(local, ".ix-route-chip", "data-side") == ["local"]
      assert local |> LazyHTML.query(".ix-route-chip.is-local") |> Enum.count() == 1

      cloud = doc(&DashboardComponents.route_chip/1, side: "cloud")
      assert text(cloud) == "Cloud"
      assert cloud |> LazyHTML.query(".ix-route-chip.is-cloud") |> Enum.count() == 1
    end

    test "an unknown side is its own neutral state, not cloud" do
      for side <- [nil, :ollama, "elsewhere"] do
        doc = doc(&DashboardComponents.route_chip/1, side: side)
        assert text(doc) == "—"
        assert attr(doc, ".ix-route-chip", "data-side") == ["unknown"]
        assert doc |> LazyHTML.query(".is-cloud, .is-local") |> Enum.count() == 0
      end
    end
  end

  describe "last_failure/1" do
    @now ~U[2026-12-11 15:00:00Z]

    test "states the fact with the time and a detail" do
      doc =
        doc(&DashboardComponents.last_failure/1,
          at: ~U[2026-12-11 14:03:07Z],
          now: @now,
          detail: "502"
        )

      assert text(doc) == "Last request failed 14:03:07 UTC · 502"
      assert attr(doc, "[data-fact]", "data-fact") == ["last-failure"]
      classes = doc |> attr("[data-fact]", "class") |> List.first() |> String.split()
      assert "badge-ghost" in classes
      refute "badge-error" in classes
    end

    test "an earlier day shows the date; no time omits it; a line and a link" do
      earlier =
        doc(&DashboardComponents.last_failure/1, at: ~U[2026-12-09 14:03:07Z], now: @now)

      assert text(earlier) == "Last request failed Dec 9, 14:03 UTC"

      line = doc(&DashboardComponents.last_failure/1, as: :line, href: "/requests/1")
      assert text(line) == "Last request failed"
      assert attr(line, "a", "href") == ["/requests/1"]
      refute line |> attr("[data-fact]", "class") |> List.first() =~ "badge"
    end
  end
end
