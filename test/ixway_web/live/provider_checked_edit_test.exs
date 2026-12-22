defmodule IxwayWeb.ProviderCheckedEditTest do
  @moduledoc """
  The providers table's edit form and Drain/Disable/Resume commit through
  the checked writers a control-MCP plan uses
  (`Ixway.Operator.GatewayChanges.update_provider/5` and `change_lifecycle/4`):
  fenced on the backend as the page showed it, logged in the topology's
  history as a page write.
  """
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, GatewayChanges, SettingChange, SettingsCache}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "w9-box",
                 "base_url" => "http://127.0.0.1:9/v1",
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

  defp backend, do: GatewayChanges.backend(Connections.stored_document(), "w9-box")

  test "an edit saves through the checked writer and a stale form is refused", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")

    page_writes =
      from c in SettingChange,
        where:
          c.setting_key == "gateway.topology" and c.source == "provider_setup" and
            is_nil(c.plan_id)

    before = Repo.aggregate(page_writes, :count)
    view |> element("#connection-w9-box-edit") |> render_click()
    view |> form("#provider-form", provider: %{label: "Studio"}) |> render_submit()
    assert backend()["label"] == "Studio"
    assert Repo.aggregate(page_writes, :count) == before + 1

    # Someone else edits the backend while the form is open.
    view |> element("#connection-w9-box-edit") |> render_click()

    assert {:ok, _} =
             Connections.add_provider(
               %{"original_id" => "w9-box", "id" => "w9-box", "label" => "Elsewhere"},
               nil
             )

    html = view |> form("#provider-form", provider: %{label: "Mine"}) |> render_submit()
    assert html =~ "it changed since this page loaded"
    assert backend()["label"] == "Elsewhere"
  end

  test "Drain and Resume go through the lifecycle fence", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/configure/providers?tab=local")
    view |> element("#connection-w9-box-drain") |> render_click()
    assert backend()["lifecycle"] == "draining"

    assert Repo.exists?(
             from c in SettingChange,
               where: c.setting_key == "gateway.topology" and c.source == "backend_lifecycle"
           )

    view |> element("#connection-w9-box-resume") |> render_click()
    assert GatewayChanges.lifecycle(Connections.stored_document(), "w9-box") == "ready"

    # Disabled elsewhere: the table reloads and fences on the new state, so
    # Resume applies.
    assert {:ok, _} = Connections.change_backend_lifecycle("w9-box", "disabled", nil)
    refute has_element?(view, "#connection-w9-box-disable")
    view |> element("#connection-w9-box-resume") |> render_click()
    assert backend()["lifecycle"] == "ready"
  end
end
