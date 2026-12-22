defmodule IxwayWeb.CodexAccountsLiveTest do
  @moduledoc """
  The Codex account lifecycle through the settings screen.

  The credential is the point. It arrives as a file, is read once, and is
  sealed — so unlike the form it replaced, there is no field it can be typed
  into and nothing to echo back. The assertions below hold the stronger
  property: neither token appears in any render, before or after import.
  """
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Ixway.Codex.{Account, Accounts}
  alias Ixway.Gateway.{Backend, Keys, Registry}
  alias Ixway.Operator.SettingsCache
  alias Ixway.Repo
  setup :register_and_log_in_user

  # Attaching a backend writes `gateway.topology`. The database write rolls
  # back with the sandbox, but the projection it published lives in ETS and
  # would otherwise outlast this test — and a store topology shadows the
  # application-env one every other topology test installs.
  setup do
    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Registry.reload()
    end)

    :ok
  end

  @access_token_marker "synthetic-access-payload"
  @refresh_token "synthetic-refresh-token"

  defp login_file(account_id) do
    claims = %{
      "exp" => System.system_time(:second) + 3600,
      "https://api.openai.com/auth" => %{
        "chatgpt_account_id" => account_id,
        "chatgpt_plan_type" => "pro"
      },
      "marker" => @access_token_marker
    }

    %{
      "auth_mode" => "chatgpt",
      "tokens" => %{
        "access_token" =>
          "test." <> Base.url_encode64(Jason.encode!(claims), padding: false) <> ".sig",
        "refresh_token" => @refresh_token
      }
    }
  end

  test "account consent, import, editable policy, and lifecycle never render credentials", %{
    conn: conn
  } do
    account_id = Ecto.UUID.generate()
    {:ok, key, _token} = Keys.create_key(%{name: "codex-consumer"})
    file = login_file(account_id)
    access_token = file["tokens"]["access_token"]

    {:ok, view, html} = live(conn, ~p"/configure/providers?new=chatgpt")
    assert html =~ "Claude subscriptions cannot be pooled"

    login =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{name: "auth.json", content: Jason.encode!(file), type: "application/json"}
      ])

    # The file is read on arrival, so this render is the first chance to leak
    # it — the preview reports the plan and account instead.
    uploaded = render_upload(login, "auth.json")
    assert uploaded =~ "ChatGPT pro plan"
    refute uploaded =~ access_token
    refute uploaded =~ @access_token_marker
    refute uploaded =~ @refresh_token
    assert has_element?(view, "#codex-import-model-selection option[value=all][selected]")

    html =
      view
      |> form("#codex-import-form",
        codex: %{
          label: "Owned test subscription",
          model_selection: "selected",
          extra_models: "gpt-test",
          key_ids: [key.id],
          ownership_confirmed: true
        }
      )
      |> render_submit()

    assert html =~ "Owned test subscription"
    refute html =~ access_token
    refute html =~ @access_token_marker
    refute html =~ @refresh_token

    [a] = Accounts.list()
    assert a.policy["models"] == ["gpt-test"]
    assert a.policy["key_ids"] == [key.id]

    assert has_element?(view, "#codex-policy-#{a.id}")
    view |> element("#codex-account-#{a.id} button[phx-value-action=pause]") |> render_click()
    assert hd(Accounts.list()).state == "paused"
    assert has_element?(view, "#codex-account-#{a.id}-state", "Paused")
    assert has_element?(view, "#codex-account-#{a.id}-resume")
    refute has_element?(view, "#codex-account-#{a.id}-pause")
  end

  # An import stores a credential; it does not create a route. Leaving those
  # two apart is what answers "backend credentials are not configured" from
  # whichever other connection the request did reach.
  test "an imported account says when nothing routes to it, and can be wired in one click", %{
    conn: conn
  } do
    {:ok, key, _token} = Keys.create_key(%{name: "codex-consumer"})
    {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

    login =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{
          name: "auth.json",
          content: Jason.encode!(login_file(Ecto.UUID.generate())),
          type: "application/json"
        }
      ])

    render_upload(login, "auth.json")

    view
    |> form("#codex-import-form",
      codex: %{
        label: "Unrouted",
        extra_models: "gpt-5.6-luna",
        key_ids: [key.id],
        ownership_confirmed: true
      }
    )
    |> render_submit()

    [a] = Accounts.list()
    backend_id = "codex-" <> a.id

    assert has_element?(view, "#codex-unrouted-#{a.id}", "Nothing routes to this account yet")
    assert :error = Registry.backend(backend_id)

    view
    |> element(~s(#codex-unrouted-#{a.id} button[phx-click="attach_codex_backend"]))
    |> render_click()

    assert {:ok, backend} = Registry.backend(backend_id)
    assert Backend.serves?(backend, "gpt-5.6-luna")
    assert backend.codex_account_id == a.id
    refute has_element?(view, "#codex-unrouted-#{a.id}")

    # The next step is said, in the reader's terms, with the configuration
    # to paste: which key to use, and Codex sending only that key.
    next_step = "#codex-next-step-#{a.id}"
    assert has_element?(view, next_step, "codex-consumer")
    assert has_element?(view, "#codex-configuration-#{a.id}-value", ~s(env_key = "IXWAY_API_KEY"))
    assert has_element?(view, "#codex-configuration-#{a.id}-value", ~s(model = "gpt-5.6-luna"))
    assert has_element?(view, "#codex-configuration-#{a.id}-copy[phx-hook]")
    refute render(view) =~ "intent with pin enabled"
  end

  test "an account card shows times, named quota windows, a plain state, and why a check failed",
       %{conn: conn} do
    {:ok, key, _token} = Keys.create_key(%{name: "codex-consumer"})

    {:ok, a} =
      Accounts.import(%{
        "label" => "Readable account",
        "ownership_confirmed" => true,
        "credentials" => login_file(Ecto.UUID.generate()),
        "policy" => %{"models" => ["gpt-test"], "key_ids" => [key.id]}
      })

    now = System.system_time(:second)
    reset = now + 3_600

    Repo.get!(Account, a.id)
    |> Ecto.Changeset.change(
      state: "active",
      checked_at: now,
      quota: %{
        "plan_type" => "pro",
        "allowed" => true,
        "windows" => [
          %{"used_percent" => 12, "reset_at" => reset, "limit_window_seconds" => 18_000},
          %{"used_percent" => 40, "reset_at" => reset + 86_400, "limit_window_seconds" => 604_800}
        ]
      }
    )
    |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/configure/providers")
    card = "#codex-account-#{a.id}"

    assert has_element?(view, "#{card}-state", "Active")
    assert has_element?(view, card, "5-hour window")
    assert has_element?(view, card, "Weekly window")

    assert has_element?(
             view,
             card,
             Calendar.strftime(DateTime.from_unix!(reset), "%Y-%m-%d %H:%M UTC")
           )

    refute render(element(view, card)) =~ "Unix"
    refute has_element?(view, "#{card}-failure")

    # A check that keeps failing no longer reads the same as one that never ran.
    Repo.get!(Account, a.id)
    |> Ecto.Changeset.change(
      state: "pending",
      checked_at: nil,
      quota: %{"sync_error" => "upstream_unavailable", "sync_failed_at" => now}
    )
    |> Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/configure/providers")

    assert has_element?(view, "#{card}-state", "Waiting for a quota check")
    assert has_element?(view, "#{card}-failure", "could not be reached")
  end

  test "an imported account's policy stays editable without retyping JSON", %{conn: conn} do
    {:ok, key, _token} = Keys.create_key(%{name: "codex-consumer"})
    {:ok, other, _token} = Keys.create_key(%{name: "codex-batch"})
    account_id = Ecto.UUID.generate()

    {:ok, view, _html} = live(conn, ~p"/configure/providers?new=chatgpt")

    login =
      file_input(view, "#codex-import-form", :codex_auth, [
        %{
          name: "auth.json",
          content: Jason.encode!(login_file(account_id)),
          type: "application/json"
        }
      ])

    render_upload(login, "auth.json")

    view
    |> form("#codex-import-form",
      codex: %{
        label: "Editable",
        extra_models: "gpt-test",
        key_ids: [key.id],
        ownership_confirmed: true
      }
    )
    |> render_submit()

    [a] = Accounts.list()

    view
    |> form("#codex-policy-#{a.id}",
      account: %{
        model_selection: "selected",
        models: ["gpt-test"],
        extra_models: "gpt-test-mini",
        key_ids: [key.id, other.id],
        foreground_reserve_percent: "35"
      }
    )
    |> render_submit()

    [updated] = Accounts.list()
    assert updated.policy["models"] == ["gpt-test", "gpt-test-mini"]
    assert updated.policy["key_ids"] == [key.id, other.id]
    assert updated.policy["foreground_reserve_percent"] == 35
  end
end
