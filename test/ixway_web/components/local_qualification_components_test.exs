defmodule IxwayWeb.LocalQualificationComponentsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias IxwayWeb.Configure.LocalQualificationChange
  alias IxwayWeb.Configure.LocalQualificationComponents

  test "review identifies the exact run, serving target, budget and assertion" do
    run_id = Ecto.UUID.generate()

    change =
      LocalQualificationChange.change(
        :trial,
        %{
          id: run_id,
          origin: "http://127.0.0.1:44109",
          summary: %{
            "split" => "confirmation",
            "backend" => "fixture",
            "model" => "tiny",
            "max_seconds" => 240,
            "resource_key" => "resource:fixture",
            "resource_generation" => 2,
            "assurance_ref" => "fixture:immutable-only"
          }
        },
        "checked revision"
      )

    entry = LocalQualificationChange.review_entry(change)
    assert entry.after =~ run_id
    details = Enum.join(entry.consequences, "\n")
    assert details =~ "confirmation · fixture/tiny · 240 seconds"
    assert details =~ "gateway http://127.0.0.1:44109"
    assert details =~ "resource:fixture generation 2"
    assert details =~ "fixture:immutable-only"
  end

  test "a protected model renders all reviewed forms with usable label bindings" do
    row = row()

    html = render_component(&LocalQualificationComponents.workflow/1, row: row)
    document = LazyHTML.from_fragment(html)

    for name <-
          ~w(gateway_fence_ref engine_fence_ref proof_ref fence_confirmed assurance_ref origin retain_artifacts) do
      [id] = document |> LazyHTML.query("[name='local[#{name}]'][id]") |> LazyHTML.attribute("id")
      assert id != ""
      assert document |> LazyHTML.query("label[for='#{id}']") |> Enum.count() == 1
    end

    assert Enum.count(
             LazyHTML.query(
               document,
               "#local-split[role='radiogroup'][aria-labelledby='local-split-label']"
             )
           ) == 1

    pickers = LazyHTML.query(document, "[phx-hook=IxwayPicker]")
    assert Enum.count(pickers) == 4

    for picker <- pickers do
      [label] = picker |> LazyHTML.query("select") |> LazyHTML.attribute("aria-labelledby")
      assert Enum.count(LazyHTML.query(document, "##{label}")) == 1
    end

    assert html =~ "Create a local workflow key in Access"
    assert Enum.count(LazyHTML.query(document, "#local-grant-form button[disabled]")) == 1
    assert html =~ "Independent confirmation"
    assert html =~ "via=cfg_providers"
    assert html =~ "Replay cannot reconstruct historical engine queues"
  end

  test "completed but failed, expired or old-generation evidence offers no grant" do
    for change <- [
          %{state: "incomplete"},
          %{
            outcomes: %{
              "cases" => %{"a" => %{"state" => "failed"}, "b" => %{"state" => "passed"}}
            }
          },
          %{completed_at: DateTime.add(DateTime.utc_now(), -86_401, :second)},
          %{resource_generation: 0}
        ] do
      row = row()
      [development, confirmation] = row.local_workflow.runs
      row = put_in(row.local_workflow.runs, [Map.merge(development, change), confirmation])
      html = render_component(&LocalQualificationComponents.workflow/1, row: row)
      refute html =~ "id=\"local-grant-form\""
      assert html =~ "Run development with independent checks"
    end
  end

  test "separate resources keep separate review drafts" do
    a = LocalQualificationChange.change(:close, %{key: "resource:a"}, 1)
    b = LocalQualificationChange.change(:close, %{key: "resource:b"}, 1)
    assert a.key != b.key
    assert a.key == LocalQualificationChange.change(:close, %{key: "resource:a"}, 2).key
  end

  test "refreshed workflow controls render the user's current selections" do
    row = row()
    [development, confirmation] = row.local_workflow.runs

    html =
      render_component(&LocalQualificationComponents.workflow/1,
        row: row,
        forms: %{
          "grant" => %{"development" => development.id, "confirmation" => confirmation.id},
          "trial" => %{"split" => "development", "retain_artifacts" => "true"}
        }
      )

    document = LazyHTML.from_fragment(html)

    for id <- [development.id, confirmation.id] do
      assert Enum.count(LazyHTML.query(document, "option[value='#{id}'][selected]")) == 1
    end

    assert Enum.count(LazyHTML.query(document, "#local-split input[value=development][checked]")) ==
             1

    assert Enum.count(LazyHTML.query(document, "input[name='local[retain_artifacts]'][checked]")) ==
             1
  end

  defp row do
    now = DateTime.utc_now()

    runs =
      for split <- ~w(development confirmation) do
        %{
          id: Ecto.UUID.generate(),
          payload: %{"split" => split},
          state: "completed",
          completed_at: now,
          expires_at: now,
          resource_generation: 1,
          outcomes: %{"cases" => %{"a" => %{"state" => "passed"}, "b" => %{"state" => "passed"}}}
        }
      end

    %{
      backend: "fixture",
      local_deployment: %{id: Ecto.UUID.generate(), reviewed_at: now},
      local_workflow: %{
        sampled_at: "fixture snapshot",
        coverage: "fixture only",
        admitted: true,
        resource_key: "resource:fixture",
        work_summary: {:error, :unknown},
        holds: [],
        protected: true,
        resource: %{generation: 1},
        runs: runs,
        grants: [],
        requests: [Ecto.UUID.generate()],
        keys: [],
        profiles: [],
        economics:
          Map.new(
            runs,
            &{&1.id,
             %{
               reported_passed_tasks: 2,
               offered_tasks: 2,
               known_subtotal_usd: nil,
               unknown_or_unpriced_requests: 4,
               total_usd: nil
             }}
          )
      }
    }
  end
end
