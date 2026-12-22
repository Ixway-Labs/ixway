defmodule IxwayWeb.ConfigureReviewTest do
  # ADR-0248 decision 2 through the page: every generic setting stages into a
  # per-page draft, the review bar counts it, the review dialog states each
  # change and its consequences, and Save commits it through the checked path
  # as one. ADR-0251 decision 4: a lapsed sign-in is verified in place and
  # the draft is saved after it, never lost.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures
  import IxwayWeb.ConfigureReview

  alias Ixway.Accounts.{MFA, UserToken}
  alias Ixway.Operator.{Setting, Settings, SettingsCache}
  alias Ixway.Repo

  @keys ~w(gateway.raw_capture gateway.max_capture_bytes retention.raw_capture_days
           retention.ledger_days insights.individual_narratives tail.max_events tail.flush_ms
           shaping.enabled shaping.retrieval security.require_mfa_for_all_roles)

  setup do
    on_exit(fn -> Enum.each(@keys, &SettingsCache.delete/1) end)
  end

  defp signed_in(conn, role, attrs \\ %{}) do
    user = user_fixture(Map.put(attrs, :role, role))
    %{conn: log_in_user(conn, user), user: user}
  end

  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end

  defp stage(view, selector, params), do: view |> form(selector, params) |> render_change()

  # The address the verification step returns to, as its hidden field holds it.
  defp return_to(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#review-verify-form input[name='user[return_to]']")
    |> LazyHTML.attribute("value")
    |> hd()
  end

  # The browser posts the form's hidden fields with what the reader typed.
  defp verify_form(view, user, typed) do
    form(view, "#review-verify-form",
      user: Map.merge(%{email: user.email, return_to: return_to(view)}, typed)
    )
  end

  describe "staging" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "a toggle stages and saves nothing; the bar counts it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      refute has_element?(view, "#review-bar")
      refute has_element?(view, "#setting-gateway-raw_capture button", "Save")

      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})

      refute Repo.get(Setting, "gateway.raw_capture")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, "#setting-gateway-raw_capture[data-dirty]")
      refute has_element?(view, "#value-gateway-raw_capture[checked]")
    end

    test "staging the value in force again unstages it", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      assert has_element?(view, "#review-bar")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "true"})
      refute has_element?(view, "#review-bar")
    end

    test "a value the setting refuses is not staged and says why", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")

      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "0.5"})

      assert has_element?(
               view,
               "#stage-error-retention-raw_capture_days",
               "enter a whole number of days"
             )

      refute has_element?(view, "#review-bar")
    end

    test "Discard empties the page's draft and saves nothing", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})
      assert has_element?(view, "#review-bar-count", "2 unsaved changes")

      view |> element("#review-bar-discard") |> render_click()

      refute has_element?(view, "#review-bar")
      refute has_element?(view, "#setting-gateway-raw_capture[data-dirty]")
      refute Repo.get(Setting, "gateway.raw_capture")
      refute Repo.get(Setting, "retention.raw_capture_days")
    end

    test "a draft stays with its page while the reader visits another tab", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      stage(view, "#setting-tail-max_events", setting: %{value: "300"})

      view |> element("#settings-tab-operations") |> render_click()
      refute has_element?(view, "#review-bar")
      assert has_element?(view, "#settings-tab-system-staged", "1 unsaved")

      view |> element("#settings-tab-system") |> render_click()
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
      assert has_element?(view, "#value-tail-max_events[value='300']")
    end

    test "Reset to default stages a reset", %{conn: conn, user: user} do
      {:ok, _} = Settings.put("tail.max_events", 300, user.id, "test")
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")

      view |> element("#reset-tail-max_events") |> render_click()
      assert Settings.value!("tail.max_events") == 300
      assert has_element?(view, "#staged-tail-max_events", "reset to default")

      save_review(view)
      refute Repo.get(Setting, "tail.max_events")
    end

    test "a compression switch stages like any row", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=shaping")
      stage(view, "#shaping-toggle-form", setting: %{value: "true"})

      refute Repo.get(Setting, "shaping.enabled")
      assert has_element?(view, "#shaping-toggle-staged", "unsaved")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
    end
  end

  describe "the review dialog" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "lists each change before → after with its consequences",
         %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})

      view |> element("#review-bar-review") |> render_click()

      assert has_element?(view, "#review-dialog-title", "Review 2 Changes")
      assert has_element?(view, "#review-gateway-raw_capture .ix-review-before", "on")
      assert has_element?(view, "#review-gateway-raw_capture .ix-review-after", "off")
      refute has_element?(view, "#review-changes .ix-scope")
      assert has_element?(view, "#review-retention-raw_capture_days .ix-review-after", "7 days")

      assert has_element?(
               view,
               "[data-consequence='gateway.raw_capture']",
               "New bodies stop being stored"
             )

      assert has_element?(
               view,
               "[data-consequence='retention.raw_capture_days']",
               "older than 7 days are deleted at the next cleanup"
             )
    end

    test "turning capture or labeling off names what it costs (ADR-0279)", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               "[data-consequence='gateway.raw_capture']",
               "outputs read from tool results need stored bodies"
             )

      {:ok, view, _} = live(conn, ~p"/configure/intelligence?tab=labeling")
      stage(view, "#setting-extract-ephemeral", setting: %{value: "false"})
      stage(view, "#setting-extract-session_tier", setting: %{value: "false"})
      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               "[data-consequence='extract.ephemeral']",
               "gets no turn or call labels"
             )

      assert has_element?(
               view,
               "[data-consequence='extract.session_tier']",
               "Sessions stop getting summaries"
             )
    end

    test "a setting that applies after restart says so", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/instance?tab=system")
      stage(view, "#setting-observe-batch_size", setting: %{value: "77"})
      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               "[data-consequence='observe.batch_size']",
               "Applies after the next restart."
             )
    end

    test "a compression switch names what turning it on means", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/optimization?tab=shaping")
      stage(view, "#shaping-toggle-form", setting: %{value: "true"})
      view |> element("#review-bar-review") |> render_click()

      assert has_element?(
               view,
               "[data-consequence='shaping.enabled']",
               "Your provider receives compressed content"
             )
    end

    test "a change can be unstaged from the dialog", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})
      view |> element("#review-bar-review") |> render_click()

      view |> element("#review-unstage-gateway-raw_capture") |> render_click()

      assert has_element?(view, "#review-dialog-title", "Review 1 Change")
      assert has_element?(view, "#review-bar-count", "1 unsaved change")
    end
  end

  describe "saving" do
    setup %{conn: conn}, do: signed_in(conn, "owner")

    test "Save commits every staged change and empties the draft", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})
      stage(view, "#setting-insights-individual_narratives", setting: %{value: "true"})

      html = save_review(view)

      assert Settings.value!("gateway.raw_capture") == false
      assert Settings.value!("retention.raw_capture_days") == 7
      assert Settings.value!("insights.individual_narratives") == true
      assert html =~ "3 changes saved"
      refute has_element?(view, "#review-bar")
    end

    test "one refused change names its field, saves nothing and keeps the whole draft",
         %{conn: conn, user: user} do
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})

      # Another operator changes one of them after it was staged.
      {:ok, _} = Settings.put("retention.raw_capture_days", 14, user.id, "test")

      save_review(view)

      assert has_element?(
               view,
               "#review-refused-retention-raw_capture_days",
               "changed after you staged it"
             )

      refute Repo.get(Setting, "gateway.raw_capture")
      assert Settings.value!("retention.raw_capture_days") == 14
      assert has_element?(view, "#review-bar-count", "2 unsaved changes")

      view |> element("#review-unstage-retention-raw_capture_days") |> render_click()
      view |> element("#review-dialog-save") |> render_click()
      assert Settings.value!("gateway.raw_capture") == false
    end

    test "a staged change the viewer may not make is refused at save", %{conn: conn} do
      %{conn: conn} = signed_in(conn, "security_admin")
      {:ok, view, _} = live(conn, ~p"/configure/data")
      assert has_element?(view, "#value-gateway-max_capture_bytes[disabled]")

      # A forged event stages a gateway knob alongside a privacy setting.
      render_change(view, "stage_setting", %{
        "setting" => %{"key" => "gateway.max_capture_bytes", "value" => "1024", "revision" => "0"}
      })

      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      save_review(view)

      assert has_element?(view, "#review-refused-gateway-max_capture_bytes")
      refute Repo.get(Setting, "gateway.max_capture_bytes")
      refute Repo.get(Setting, "gateway.raw_capture")
    end

    test "a setting from another page cannot be staged here", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/configure/data")

      render_change(view, "stage_setting", %{
        "setting" => %{"key" => "tail.max_events", "value" => "300", "revision" => "0"}
      })

      refute has_element?(view, "#review-bar")
    end
  end

  describe "a lapsed sign-in (ADR-0251 decision 4)" do
    test "Save asks for verification in place, and the draft saves after it", %{conn: conn} do
      %{conn: conn, user: user} = signed_in(conn, "owner")
      user = set_password(user)
      conn = log_in_user(conn, authenticated_fixture(user))

      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      stage(view, "#setting-retention-raw_capture_days", setting: %{value: "7"})
      expire(user)

      save_review(view)

      assert has_element?(view, "#review-verify-form")
      assert has_element?(view, "#review-dialog-title", "Review 2 Changes")
      refute Repo.get(Setting, "gateway.raw_capture")

      verify = verify_form(view, user, %{password: valid_user_password()})
      render_submit(verify)
      signed_in = follow_trigger_action(verify, conn)
      destination = redirected_to(signed_in)
      assert destination =~ "/configure/data?draft="

      {:ok, returned, _} = live(signed_in, destination)
      render(returned)

      assert Settings.value!("gateway.raw_capture") == false
      assert Settings.value!("retention.raw_capture_days") == 7
      refute has_element?(returned, "#review-bar")
    end

    test "an enrolled account verifies with its authenticator code too", %{conn: conn} do
      %{conn: conn, user: user} = signed_in(conn, "owner")
      user = set_password(user)
      secret = :crypto.strong_rand_bytes(20)

      user =
        Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

      conn = log_in_user(conn, authenticated_fixture(user))
      {:ok, view, _} = live(conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      expire(user)
      save_review(view)

      assert has_element?(view, "#review-verify-code")

      verify =
        verify_form(view, user, %{
          password: valid_user_password(),
          totp_code: MFA.code(secret)
        })

      render_submit(verify)
      signed_in = follow_trigger_action(verify, conn)
      {:ok, returned, _} = live(signed_in, redirected_to(signed_in))
      render(returned)

      assert Settings.value!("gateway.raw_capture") == false
    end

    test "a draft carried for another account restores nothing", %{conn: conn} do
      %{conn: owner_conn, user: owner} = signed_in(conn, "owner")
      owner = set_password(owner)
      owner_conn = log_in_user(owner_conn, authenticated_fixture(owner))
      {:ok, view, _} = live(owner_conn, ~p"/configure/data")
      stage(view, "#setting-gateway-raw_capture", setting: %{value: "false"})
      expire(owner)
      save_review(view)

      path = return_to(view)

      %{conn: other} = signed_in(build_conn(), "owner")
      {:ok, stranger, html} = live(other, path)
      render(stranger)

      assert html =~ "could not be restored"
      refute Repo.get(Setting, "gateway.raw_capture")
    end
  end
end
