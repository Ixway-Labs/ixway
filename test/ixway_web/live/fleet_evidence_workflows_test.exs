defmodule IxwayWeb.FleetEvidenceWorkflowsTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Fleet.Calibration
  alias Ixway.Gateway.{Capability, Registry}
  alias Ixway.Operator.{Connections, GatewayConfig, SettingsCache}

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "calibration-gpu",
          engine: :vllm,
          dialect: :openai_chat,
          base_url: "http://127.0.0.1:1",
          models: ["model"],
          auth: :none,
          max_parallel: 2,
          resource_group: "gpu",
          replica_group: "pair",
          deployment_revision: "deploy-1",
          location: :local,
          model_profiles: %{
            "model" => %{
              "revision" => "weights-1",
              "quantization" => "q4",
              "context_tokens" => 8192
            }
          }
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil,
      declared_capabilities: [
        %{backend: "calibration-gpu", model: "model", class: :standard, capabilities: [:tools]}
      ]
    )

    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()
    Capability.put("calibration-gpu", "model", [:tools], :declared, :standard)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp measurements do
    {:ok, backend} = Registry.backend("calibration-gpu")

    sample = %{
      "id" => "one",
      "observed_at" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -60, :second)),
      "input_tokens" => 1024,
      "output_tokens" => 128,
      "prefill_ms" => 2048,
      "decode_ms" => 6400,
      "concurrency" => 1,
      "state" => "warm",
      "cache_state" => "uncached",
      "token_source" => "engine",
      "timing_source" => "engine"
    }

    Calibration.template(backend, "model")
    |> Map.put("source_ref", "reviewed-run")
    |> Map.put("samples", [sample])
  end

  defp manifest do
    now = DateTime.utc_now()

    %{
      "schema_version" => 1,
      "generation" => "review-1",
      "source_ref" => "external-evaluation",
      "evaluated_at" => DateTime.to_iso8601(DateTime.add(now, -60, :second)),
      "expires_at" => DateTime.to_iso8601(DateTime.add(now, 86_400, :second)),
      "models" => [
        %{
          "id" => "catalog/model",
          "revision" => "weights-1",
          "tier" => "frontier",
          "confidence" => 0.9,
          "axes" => [
            %{"name" => "coding", "unit" => "fraction", "value" => 0.8, "confidence" => 0.9}
          ],
          "targets" => [%{"backend" => "calibration-gpu", "model" => "model"}]
        }
      ]
    }
  end

  defp review_calibration(view) do
    view
    |> form("#fleet-calibration-form",
      calibration: %{
        target: Jason.encode!(["calibration-gpu", "model"]),
        document: Jason.encode!(measurements())
      }
    )
    |> render_submit()
  end

  test "calibration review is inert and explicit save keeps incomplete evidence visible", %{
    conn: conn
  } do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    review_calibration(view)
    assert has_element?(view, "#fleet-calibration-review", "500.0 tok/s")

    for anchor <- ~w(calibrate-a-deployment external-model-performance-contract) do
      assert has_element?(view, ~s(a[href="/docs/local-inference##{anchor}"]))
    end

    assert has_element?(view, "#fleet-calibration-review", "declared order")
    {:ok, before_save} = Registry.backend("calibration-gpu")
    refute before_save.model_profiles["model"]["calibration"]
    view |> element("#save-fleet-calibration") |> render_click()
    {:ok, saved} = Registry.backend("calibration-gpu")
    assert saved.model_profiles["model"]["calibration"]["sample_count"] == 1
    assert saved.model_profiles["model"]["decode_tps"] == 20.0
    assert Capability.describe("calibration-gpu", "model").class == :standard
    open_specs(view)
    assert has_element?(view, "#model-specs-calibration", "incomplete coverage")
  end

  test "prepare template and drafts survive refresh without making provider requests", %{
    conn: conn
  } do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#fleet-calibration-form",
      calibration: %{target: Jason.encode!(["calibration-gpu", "model"]), document: ""}
    )
    |> render_change()

    view |> element("button[phx-click=prepare_calibration]") |> render_click()
    html = render(view)
    assert html =~ "weights-1"
    assert html =~ "artifact_revision"

    view
    |> form("#fleet-calibration-form", calibration: %{document: "unsaved-draft"})
    |> render_change()

    send(view.pid, :refresh)
    assert render(view) =~ "unsaved-draft"
    {:ok, backend} = Registry.backend("calibration-gpu")
    refute backend.model_profiles["model"]["calibration"]
  end

  test "deployment changes between review and save refuse publication", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    review_calibration(view)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "original_id" => "calibration-gpu",
                 "id" => "calibration-gpu",
                 "deployment_revision" => "deploy-2"
               },
               nil
             )

    view |> element("#save-fleet-calibration") |> render_click()
    assert has_element?(view, "#fleet-calibration-error", "changed since review")
    {:ok, backend} = Registry.backend("calibration-gpu")
    assert backend.deployment_revision == "deploy-2"
    refute backend.model_profiles["model"]["calibration"]
  end

  test "explicit manual override removes measurement attribution", %{conn: conn} do
    assert {:ok, _} = Connections.save_calibration(measurements(), nil)
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    open_specs(view)
    assert has_element?(view, "#model-specs-calibration", "incomplete coverage")

    view
    |> form("#model-specs-form",
      specs: %{profile: %{decode_tps: "31", clear_calibration: "true"}}
    )
    |> render_change()

    view |> element("#review-bar-save") |> render_click()

    {:ok, backend} = Registry.backend("calibration-gpu")
    refute backend.model_profiles["model"]["calibration"]
    assert backend.model_profiles["model"]["decode_tps"] == 31
    open_specs(view)
    assert has_element?(view, "#model-specs-calibration", "Manual declaration")
  end

  test "re-posting the displayed deployment values stages nothing and keeps the evidence", %{
    conn: conn
  } do
    assert {:ok, _} = Connections.save_calibration(measurements(), nil)
    {:ok, original} = Registry.backend("calibration-gpu")
    evidence = original.model_profiles["model"]["calibration"]

    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    open_specs(view)
    view |> form("#model-specs-form", specs: %{}) |> render_change()
    refute has_element?(view, "#review-bar")

    {:ok, saved} = Registry.backend("calibration-gpu")
    assert saved.model_profiles["model"]["calibration"] == evidence

    assert %{state: :current, reason: :matching_evidence} =
             Calibration.status(saved.model_profiles["model"], saved, "model")

    assert has_element?(view, "#model-specs-calibration", "incomplete coverage")
  end

  defp open_specs(view) do
    row =
      "#model-" <> Base.url_encode64(Jason.encode!(["calibration-gpu", "model"]), padding: false)

    view |> element(row <> "-specs") |> render_click()
  end

  test "quality proposal requires explicit save and preserves capabilities and hardware profile",
       %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#model-performance-form", performance: %{document: Jason.encode!(manifest())})
    |> render_submit()

    assert has_element?(view, "#model-performance-review", "standard → frontier")
    assert Capability.describe("calibration-gpu", "model").class == :standard
    view |> element("#save-model-performance") |> render_click()
    descriptor = hd(GatewayConfig.editable()["declared_capabilities"])
    assert descriptor["class"] == "frontier"
    assert descriptor["capabilities"] == ["tools"]
    assert descriptor["performance_evidence"]["generation"] == "review-1"
    {:ok, backend} = Registry.backend("calibration-gpu")
    assert backend.model_profiles["model"]["revision"] == "weights-1"
    assert GatewayConfig.editable()["intents"] == []
  end

  test "changed artifacts refuse a previously reviewed quality import", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#model-performance-form", performance: %{document: Jason.encode!(manifest())})
    |> render_submit()

    assert {:ok, _} =
             Connections.save_model_profile(
               %{"backend" => "calibration-gpu", "model" => "model", "revision" => "weights-2"},
               nil
             )

    view |> element("#save-model-performance") |> render_click()
    assert has_element?(view, "#model-performance-error", "artifact revision changed")
    assert Capability.describe("calibration-gpu", "model").class == :standard
  end

  test "concurrent profile edits invalidate an already reviewed calibration", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    review_calibration(view)

    assert {:ok, _} =
             Connections.save_model_profile(
               %{"backend" => "calibration-gpu", "model" => "model", "decode_tps" => "99"},
               nil
             )

    view |> element("#save-fleet-calibration") |> render_click()
    assert has_element?(view, "#fleet-calibration-error", "changed since review")
    {:ok, backend} = Registry.backend("calibration-gpu")
    assert backend.model_profiles["model"]["decode_tps"] == 99
    refute backend.model_profiles["model"]["calibration"]
  end

  test "concurrent quality edits invalidate the visible proposal", %{conn: conn} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#model-performance-form", performance: %{document: Jason.encode!(manifest())})
    |> render_submit()

    assert {:ok, _} =
             Connections.save_models(
               [
                 %{
                   "backend" => "calibration-gpu",
                   "model" => "model",
                   "class" => "light",
                   "capabilities" => ["tools"]
                 }
               ],
               nil
             )

    view |> element("#save-model-performance") |> render_click()
    assert has_element?(view, "#model-performance-error", "changed since review")
    assert Capability.describe("calibration-gpu", "model").class == :light
  end

  test "quality import preserves catalogue-following inventory and durable provenance", %{
    conn: conn
  } do
    assert {:ok, _} =
             Connections.add_provider(
               %{"original_id" => "calibration-gpu", "id" => "calibration-gpu", "models" => ""},
               nil
             )

    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#model-performance-form", performance: %{document: Jason.encode!(manifest())})
    |> render_submit()

    view |> element("#save-model-performance") |> render_click()
    assert hd(GatewayConfig.editable()["backends"])["models"] == []
    evidence = hd(GatewayConfig.editable()["declared_capabilities"])["performance_evidence"]
    assert evidence["generation"] == "review-1"

    assert {:ok, _} =
             Connections.save_model_profile(
               %{"backend" => "calibration-gpu", "model" => "model", "load_ms" => "10"},
               nil
             )

    assert hd(GatewayConfig.editable()["declared_capabilities"])["performance_evidence"] ==
             evidence

    assert hd(GatewayConfig.editable()["backends"])["models"] == []
  end

  test "revocation after review prevents calibration publication", %{conn: conn, user: user} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    review_calibration(view)
    before = GatewayConfig.editable()
    Ixway.Repo.update!(Ecto.Changeset.change(user, role: "member"))
    view |> element("#save-fleet-calibration") |> render_click()
    assert GatewayConfig.editable() == before
  end

  test "revocation after review prevents quality publication", %{conn: conn, user: user} do
    {:ok, view, _} =
      live_isolated(conn, IxwayWeb.ProviderManagerHost, session: Plug.Conn.get_session(conn))

    view
    |> form("#model-performance-form", performance: %{document: Jason.encode!(manifest())})
    |> render_submit()

    before = GatewayConfig.editable()
    Ixway.Repo.update!(Ecto.Changeset.change(user, role: "member"))
    view |> element("#save-model-performance") |> render_click()
    assert GatewayConfig.editable() == before
  end

  test "unchanged topology refresh expires displayed calibration" do
    {:ok, backend} = Registry.backend("calibration-gpu")

    revision = IxwayWeb.ProviderManagerComponent.revision()

    expired = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -1, :second))

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        revision: revision,
        selected: nil,
        rows: [
          %{
            key: Jason.encode!([backend.id, "model"]),
            backend: backend.id,
            model: "model",
            calibration: %{state: :current, expires_at: expired}
          }
        ]
      }
    }

    assert {:ok, refreshed} = IxwayWeb.ProviderManagerComponent.update(%{}, socket)
    assert hd(refreshed.assigns.rows).calibration.state == :stale
  end
end
