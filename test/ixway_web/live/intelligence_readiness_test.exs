defmodule IxwayWeb.Configure.IntelligenceReadinessTest do
  @moduledoc """
  The readiness checklist's disclosure: open while anything is not ready,
  collapsed to one healthy line once every feature is.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.Configure.IntelligenceReadiness

  @ids ~w(labels sessions categories ask explore fingerprints)

  defp rows(states) do
    for {id, state} <- Enum.zip(@ids, states) do
      %{
        id: id,
        title: String.capitalize(id),
        state: state,
        detail: "#{id} detail",
        fix: if(state != :ready, do: %{path: "/configure/intelligence#x", label: "Fix"}),
        action: nil
      }
    end
  end

  defp checklist(rows) do
    render_component(&IntelligenceReadiness.checklist/1, rows: rows, can_manage: true)
    |> LazyHTML.from_fragment()
  end

  defp one(doc, selector) do
    found = LazyHTML.query(doc, selector)
    assert Enum.count(found) == 1, "expected one #{selector}"
    found
  end

  test "every feature ready collapses to one healthy line, rows kept" do
    doc = checklist(rows(List.duplicate(:ready, 6)))

    details = one(doc, "details#intelligence-readiness")
    assert LazyHTML.attribute(details, "open") == []

    summary = one(doc, "#intelligence-readiness > summary")
    assert LazyHTML.text(summary) =~ "Intelligence fully configured"
    assert LazyHTML.text(summary) =~ "Ready"
    assert LazyHTML.text(summary) =~ "6 of 6 ready"

    assert Enum.count(LazyHTML.query(doc, "#intelligence-readiness [data-state=ready]")) == 6
    one(doc, "#intelligence-readiness #intelligence-readiness-ready")
  end

  test "anything not ready opens it, says so in words, and keys it to what is not ready" do
    doc = checklist(rows([:ready, :off, :needs_setup, :ready, :ready, :ready]))

    details = one(doc, "details#intelligence-readiness[open]")
    assert LazyHTML.attribute(details, "data-open-key") == ["categories sessions"]

    summary = one(doc, "#intelligence-readiness > summary")
    assert LazyHTML.text(summary) =~ "Needs setup"
    assert LazyHTML.text(summary) =~ "4 of 6 ready"
    refute LazyHTML.text(summary) =~ "fully configured"

    # Needs setup, then off, then the shared Ready line.
    order =
      doc
      |> LazyHTML.query("#intelligence-readiness [data-state]")
      |> Enum.map(&(&1 |> LazyHTML.attribute("data-state") |> hd()))

    assert order == ~w(needs_setup off ready ready ready ready)
  end

  test "only Off features read as Off in the summary" do
    doc = checklist(rows([:ready, :off, :ready, :ready, :ready, :ready]))
    one(doc, "details#intelligence-readiness[open]")
    summary = one(doc, "#intelligence-readiness > summary")
    assert LazyHTML.text(summary) =~ "Some features off"
    refute LazyHTML.text(summary) =~ "Needs setup"
  end
end
