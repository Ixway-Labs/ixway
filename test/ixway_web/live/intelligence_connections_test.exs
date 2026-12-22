defmodule IxwayWeb.IntelligenceConnectionsTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview

  alias Ixway.Accounts.UserToken
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Intelligence.{ConnectionCheck, Connections}
  alias Ixway.Operator.{Secrets, Setting, Settings, SettingsCache}
  alias Ixway.Repo

  setup %{conn: conn} do
    on_exit(fn ->
      for key <- [
            "ask.enabled",
            "ask.model",
            "extract.backend",
            "extract.model",
            Connections.setting()
          ],
          do: SettingsCache.delete(key)

      Registry.reload()
    end)

    user = user_fixture(%{role: "owner"})
    %{conn: log_in_user(conn, user), user: user}
  end

  test "a same-host connection is private and inert until its reviewed Ask assignment", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/configure/intelligence?tab=connections")
    view |> element("#intel-kind-same_host") |> render_click()
    assert has_element?(view, "#intel-endpoint-help", "pod")

    assert has_element?(
             view,
             ~s(a[href="/docs/local-inference#run-ixway-intelligence-on-your-hardware"]),
             "Engine deployment guide"
           )

    view
    |> form("#intel-connection-form",
      connection: %{name: "sidecar", base_url: "http://127.0.0.1:11434", model: "local-chat"}
    )
    |> render_submit()

    assert has_element?(view, "#review-dialog", "private to Ixway Intelligence")
    assert Connections.list() == %{}
    save_review(view)

    assert %{"sidecar" => %{"model" => "local-chat"}} = Connections.list()
    assert Settings.value!("ask.enabled") == false
    refute Repo.get_by(Key, role: "ask")
    refute Enum.any?(Registry.backends(), &(&1.id =~ "sidecar"))

    view |> element("#intel-sources a", "Use connection") |> render_click()
    view |> form("#intel-connection-form", connection: %{features: ["ask"]}) |> render_submit()
    assert has_element?(view, "#review-dialog", "Stored-content access is off")
    assert has_element?(view, "#review-dialog", "$0.25 spending threshold")
    assert Settings.value!("ask.enabled") == false
    save_review(view)
    assert Settings.value!("ask.model") == Connections.selector("sidecar")
    assert Settings.value!("ask.enabled")
    assert %Key{status: "active", raw_capture: false} = Repo.get_by(Key, role: "ask")
    {:ok, ask, _} = live(conn, "/configure/intelligence?tab=ask")
    assert has_element?(ask, "#setting-ask-model option[selected]", "sidecar")
  end

  test "preparing compatibility checks reviews the key without running a probe or activating features",
       %{conn: conn} do
    Keys.warm_cache()

    source = %{
      "kind" => "same_host",
      "model" => "tiny",
      "dialect" => "openai_chat",
      "base_url" => "http://127.0.0.1:49111"
    }

    assert {:ok, _} = Settings.put(Connections.setting(), %{"lab" => source})
    settings = Repo.all(from s in Setting, order_by: s.key)
    {:ok, view, _} = live(conn, "/configure/intelligence?tab=connections&use=lab")
    assert has_element?(view, "#intel-check-routing[disabled]")
    assert has_element?(view, "#intel-checks", "may incur charges")
    render_click(view, "intel_verify", %{"feature" => "routing"})
    render_async(view)
    refute Repo.get_by(Key, role: "intelligence_check")
    refute Repo.exists?(ConnectionCheck)

    view |> element("#intel-prepare-check") |> render_click()
    assert has_element?(view, "#review-dialog", "six synthetic calls per minute")
    assert has_element?(view, "#review-dialog", "raw capture off")
    render_click(view, "discard_draft")
    refute Repo.get_by(Key, role: "intelligence_check")

    view |> element("#intel-prepare-check") |> render_click()
    save_review(view)

    assert %Key{status: "active", raw_capture: false, rpm_limit: 6} =
             Repo.get_by(Key, role: "intelligence_check")

    assert has_element?(view, "#intel-check-routing:not([disabled])")
    refute has_element?(view, "#intel-prepare-check")
    refute Repo.exists?(ConnectionCheck)
    assert Repo.all(from s in Setting, order_by: s.key) == settings
  end

  test "a lapsed sign-in cannot disclose a private source through a bookmarked editor", %{
    conn: conn,
    user: user
  } do
    source = %{
      "kind" => "hosted",
      "model" => "private-model",
      "dialect" => "openai_chat",
      "base_url" => "https://private.example"
    }

    assert {:ok, _} = Settings.put(Connections.setting(), %{"private-source" => source})

    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )

    {:ok, view, _} = live(conn, "/configure/intelligence?tab=connections&edit=private-source")
    assert has_element?(view, "#intel-sources", "current operator sign-in")
    refute has_element?(view, "#intel-editor")
    refute render(view) =~ "private.example"
  end

  test "storing a provider credential refreshes the picker without losing entered connection fields",
       %{conn: conn} do
    {:ok, view, _} = live(conn, "/configure/intelligence?tab=connections&new=hosted")

    view
    |> form("#intel-connection-form",
      connection: %{name: "team", base_url: "https://inference.example", model: "small"}
    )
    |> render_change()

    assert has_element?(view, "#intel-secret")

    assert {:ok, _} =
             Secrets.put(%{
               name: "team-intelligence",
               purpose: "provider",
               value: "fixture-secret-never-shown"
             })

    assert has_element?(view, "#intel-secret option[value='team-intelligence']")
    assert has_element?(view, "#intel-name[value='team']")
    assert has_element?(view, "#intel-model[value='small']")
    refute render(view) =~ "fixture-secret-never-shown"

    view
    |> form("#intel-connection-form", connection: %{secret: "team-intelligence"})
    |> render_change()

    view
    |> form("#intel-connection-form", connection: %{base_url: "https://new.example"})
    |> render_change()

    refute has_element?(view, "#intel-secret option[value='team-intelligence'][selected]")
  end

  test "removal is reviewed and refuses a connection assigned even to a disabled feature", %{
    conn: conn
  } do
    source = %{
      "kind" => "same_host",
      "model" => "small",
      "dialect" => "openai_chat",
      "base_url" => "http://localhost:8877"
    }

    assert {:ok, _} = Settings.put(Connections.setting(), %{"lab" => source})
    path = "/configure/intelligence?tab=connections&edit=lab"
    {:ok, view, _} = live(conn, path)
    view |> element("#intel-remove") |> render_click()
    assert has_element?(view, "#review-dialog", "Remove Intelligence connection lab")
    assert {:ok, _} = Settings.put("ask.model", Connections.selector("lab"))
    save_review(view)
    assert has_element?(view, "#review-dialog", "Reassign")
    assert Connections.list()["lab"] == source

    {:ok, next, _} = live(conn, path)
    assert has_element?(next, "#intel-remove[disabled]")
    assert {:ok, _} = Settings.put("ask.model", "other-model")
    {:ok, unassigned, _} = live(conn, path)
    unassigned |> element("#intel-remove") |> render_click()
    save_review(unassigned)
    refute Map.has_key?(Connections.list(), "lab")
  end

  test "connection and labeling assignment commit together with the effective consent shown", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/configure/intelligence")
    view |> element("#intel-choose-labels") |> render_click()
    view |> element("#intel-kind-hosted") |> render_click()
    assert has_element?(view, ~s(input[value=labeling][checked]))

    view
    |> form("#intel-connection-form",
      connection: %{name: "label-service", base_url: "https://inference.example", model: "small"}
    )
    |> render_submit()

    assert has_element?(view, "#review-dialog", "In-memory analysis")
    assert has_element?(view, "#review-dialog", "Session summaries")
    save_review(view)

    assert Settings.value!("extract.model") == Connections.selector("label-service")
    assert Settings.value!("extract.backend") == "self"
    assert Repo.get_by(Key, role: "extraction")
    {:ok, labeling, _} = live(conn, "/configure/intelligence?tab=labeling")
    assert has_element?(labeling, "#setting-extract-model option[selected]", "label-service")
    refute Repo.get_by(Key, role: "ask")
  end

  test "a changed privacy choice invalidates the whole draft", %{conn: conn} do
    {:ok, view, _} = live(conn, "/configure/intelligence?tab=connections&new=network&feature=ask")

    view
    |> form("#intel-connection-form",
      connection: %{name: "team-engine", base_url: "https://gpu.internal", model: "small"}
    )
    |> render_submit()

    on_exit(fn -> SettingsCache.delete("ask.include_content") end)
    {:ok, _} = Settings.put("ask.include_content", true, nil, "test")
    save_review(view)

    assert has_element?(view, "#review-dialog", "settings changed")
    refute Map.has_key?(Connections.list(), "team-engine")
    refute Repo.get_by(Key, role: "ask")
  end
end
