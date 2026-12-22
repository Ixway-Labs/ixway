defmodule IxwayWeb.ConfigureModelSettingsTest do
  @moduledoc """
  Gateway › Providers & Models › Model specs: a model's concurrency cap and
  reasoning default (ADR-0272), staged into the review bar and saved through
  the checked topology write, with only the reasoning controls the catalogue
  lists for the model offered or accepted.
  """
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{InFlight, Registry, SpeedEstimate}
  alias Ixway.Operator.Connections
  alias Ixway.Operator.SettingsCache

  # The bundled catalogue lists effort low/medium/high and thinking on or off
  # for this model.
  @model "claude-opus-4-5"

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    :ets.delete(SettingsCache.table(), "routing.profiles")
    Registry.reload()
    InFlight.reset()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      :ets.delete(SettingsCache.table(), "routing.profiles")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      InFlight.reset()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "anthropic-prod",
                 "provider" => "anthropic",
                 "dialect" => "anthropic",
                 "engine" => "cloud",
                 "base_url" => "https://api.anthropic.com",
                 "models" => @model,
                 "auth" => "env",
                 "credential_env" => "ANTHROPIC_TEST_KEY"
               },
               nil
             )

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "gpu-box",
                 "base_url" => "http://127.0.0.1:1",
                 "dialect" => "openai_chat",
                 "engine" => "ollama",
                 "location" => "local",
                 "models" => "qwen3-coder:30b",
                 "auth" => "none"
               },
               nil
             )

    :ok
  end

  defp row(backend, model),
    do: "#model-" <> Base.url_encode64(Jason.encode!([backend, model]), padding: false)

  defp open_specs(conn, backend, model) do
    {:ok, view, _} =
      live(
        conn,
        IxwayWeb.Configure.tab_path(
          "providers",
          if(backend == "gpu-box", do: "local", else: "cloud")
        )
      )

    # The table opens on Enabled; this connection's model is listed but not yet served.
    view |> form("#model-filter", filter: %{show: "all"}) |> render_change()
    view |> element(row(backend, model) <> "-specs") |> render_click()
    view
  end

  test "a quiet model shows its long-run speed, labelled with its evidence", %{conn: conn} do
    on_exit(fn -> SpeedEstimate.publish(%{}) end)
    newest = DateTime.to_unix(~U[2026-09-15 10:00:00Z])

    SpeedEstimate.publish(%{
      {"anthropic-prod", @model} => %{
        output_tps: %{value: 81.7, samples: 9152, weight: 0.001, newest_at: newest},
        ttft_ms: %{value: 640.0, samples: 9152, weight: 0.001, newest_at: newest},
        duration_ms: nil
      }
    })

    view = open_specs(conn, "anthropic-prod", @model)

    assert has_element?(view, "#model-specs-throughput", "tok/s")
    assert has_element?(view, "#model-specs-throughput [data-source=baseline]", "history")

    assert has_element?(
             view,
             "#model-specs-throughput [data-evidence]",
             "9,152 samples · newest 2026-09-15"
           )

    assert has_element?(view, "#model-specs-ttft [data-source=baseline]")
    refute has_element?(view, "#model-specs-response")

    # A model with no evidence and no declaration stays unknown, never zero.
    view = open_specs(conn, "gpu-box", "qwen3-coder:30b")
    assert has_element?(view, "#model-specs-throughput", "—")
    refute has_element?(view, "#model-specs-throughput [data-source]")
  end

  test "both settings stage into the review bar and save together", %{conn: conn} do
    view = open_specs(conn, "anthropic-prod", @model)

    assert has_element?(view, "#model-specs-max-in-flight")
    assert has_element?(view, "#model-specs-reasoning-effort option[value=medium]")
    refute has_element?(view, "#model-specs-reasoning-effort option[value=max]")
    assert has_element?(view, "#model-specs-thinking option[value=enabled]")

    refute has_element?(view, "#model-specs-thinking-budget")

    view
    |> form("#model-specs-form",
      specs: %{settings: %{max_in_flight: "2", reasoning_effort: "medium", thinking: "enabled"}}
    )
    |> render_change()

    # The budget is asked for once thinking is on.
    view
    |> form("#model-specs-form", specs: %{settings: %{thinking_budget: "4096"}})
    |> render_change()

    assert has_element?(view, "#review-bar-count", "1 unsaved change")
    assert {:ok, backend} = Registry.backend("anthropic-prod")
    assert backend.model_settings == %{}

    view |> element("#review-bar-review") |> render_click()
    entry = "#review-model-anthropic-prod-claude-opus-4-5"
    assert has_element?(view, entry <> " .ix-review-after", "Max in flight 2")
    assert has_element?(view, entry <> " .ix-review-after", "Default reasoning effort medium")

    view |> element("#review-dialog-save") |> render_click()
    refute has_element?(view, "#review-bar")

    assert {:ok, backend} = Registry.backend("anthropic-prod")

    assert backend.model_settings[@model] == %{
             max_in_flight: 2,
             reasoning_effort: "medium",
             thinking: :enabled,
             thinking_budget: 4096
           }
  end

  test "a model the catalogue does not carry offers the cap and no reasoning controls", %{
    conn: conn
  } do
    view = open_specs(conn, "gpu-box", "qwen3-coder:30b")
    assert has_element?(view, "#model-specs-max-in-flight")
    refute has_element?(view, "#model-specs-reasoning-effort")
    refute has_element?(view, "#model-specs-thinking")
    assert has_element?(view, "#model-specs-reasoning-none")
  end

  test "the panel and the row show in-flight requests against the cap", %{conn: conn} do
    assert {:ok, _} =
             Connections.save_model_specs(
               [
                 %{
                   "backend" => "anthropic-prod",
                   "model" => @model,
                   "settings" => %{"max_in_flight" => "2"}
                 }
               ],
               nil
             )

    lease = InFlight.checkout("anthropic-prod", nil, @model)
    view = open_specs(conn, "anthropic-prod", @model)

    assert has_element?(view, "#model-specs-in-flight", "1 of 2")
    assert has_element?(view, row("anthropic-prod", @model) <> "-specs", "1/2 in flight")
    InFlight.checkin(lease)
  end

  test "the save refuses a reasoning control the catalogue does not list" do
    assert {:error, message} =
             Connections.save_model_specs(
               [
                 %{
                   "backend" => "anthropic-prod",
                   "model" => @model,
                   "settings" => %{"reasoning_effort" => "max"}
                 }
               ],
               nil
             )

    assert message =~ "does not list reasoning effort max"

    assert {:error, budget} =
             Connections.save_model_specs(
               [
                 %{
                   "backend" => "anthropic-prod",
                   "model" => @model,
                   "settings" => %{"thinking" => "enabled", "thinking_budget" => "100"}
                 }
               ],
               nil
             )

    assert budget =~ "at least 1024 tokens"

    assert {:ok, backend} = Registry.backend("anthropic-prod")
    assert backend.model_settings == %{}
  end

  test "a role without Providers & models configuration cannot stage a setting", %{conn: conn} do
    finance = Ixway.AccountsFixtures.user_fixture(%{role: "finance"})
    {:ok, view, _} = live(log_in_user(conn, finance), ~p"/configure/pricing")

    render_hook(view, "stage_model_specs", %{
      "specs" => %{
        "backend" => "anthropic-prod",
        "model" => @model,
        "settings" => %{"max_in_flight" => "1", "reasoning_effort" => "low"}
      }
    })

    refute has_element?(view, "#review-bar")
    assert {:ok, backend} = Registry.backend("anthropic-prod")
    assert backend.model_settings == %{}
  end
end
