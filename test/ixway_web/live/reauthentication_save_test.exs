defmodule IxwayWeb.ReauthenticationSaveTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import IxwayWeb.ConfigureReview
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.{MFA, UserToken}
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Settings, SettingsCache, SystemOneProfiles}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config
  alias IxwayWeb.Configure.Review
  alias IxwayWeb.UserAuth

  @key "security.require_mfa_for_authority_roles"

  setup :register_and_log_in_user

  setup %{user: user} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    keys = ["routing.system_one.profiles", "gateway.topology"]
    cached = Map.new(keys, &{&1, :ets.lookup(SettingsCache.table(), &1)})

    on_exit(fn ->
      for {key, values} <- cached do
        SettingsCache.delete(key)
        Enum.each(values, &:ets.insert(SettingsCache.table(), &1))
      end

      Registry.reload()
    end)

    %{user: user}
  end

  test "a judge staged before the sign-in lapsed asks to verify in place and saves nothing",
       ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/routing?tab=judges")
    view |> element("#system-one-new-judge") |> render_click()

    params =
      SystemOneProfiles.defaults()
      |> Map.put("name", "unsaved-judge")
      |> Map.put("model", "local-judge")
      |> Map.put("provider", "endpoint")
      |> Map.put("base_url", "http://localhost:9999")
      |> Map.put("residency", "local")
      |> Map.put("credential_kind", "none")
      |> Map.drop([
        "credential",
        "credential_name",
        "rates",
        "cards",
        "account_id",
        "original_name" | durations()
      ])

    # A provider change resets its connection fields, so it is chosen first.
    view |> form("#system-one-judge-form", judge: %{"provider" => "endpoint"}) |> render_change()
    view |> form("#system-one-judge-form", judge: params) |> render_change()
    assert has_element?(view, "#review-bar")
    expire(ctx.user)

    save_review(view)
    assert has_element?(view, "#review-verify")
    assert {:error, _} = Config.fetch("unsaved-judge")
    assert has_element?(view, "#review-bar")

    # A newly authenticated visit can save; the refused review is never replayed.
    conn =
      log_in_user(ctx.conn, authenticated_fixture(Repo.get!(Ixway.Accounts.User, ctx.user.id)))

    {:ok, fresh, _} = live(conn, "/configure/routing?tab=judges")
    assert {:error, _} = Config.fetch("unsaved-judge")
    fresh |> element("#system-one-new-judge") |> render_click()
    fresh |> form("#system-one-judge-form", judge: %{"provider" => "endpoint"}) |> render_change()
    fresh |> form("#system-one-judge-form", judge: params) |> render_change()
    save_review(fresh)
    assert {:ok, _} = Config.fetch("unsaved-judge")
  end

  test "a routing profile staged before the sign-in lapsed asks to verify and keeps the draft",
       ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/routing?profile=new")
    draft = %{name_suffix: "unsaved-profile"}
    view |> form("#routing-profile-form", profile: draft) |> render_change()
    before = Settings.value!("gateway.topology")
    expire(ctx.user)

    save_review(view)
    assert has_element?(view, "#review-verify")
    assert Settings.value!("gateway.topology") == before
    view |> element("#review-dialog-cancel") |> render_click()

    assert has_element?(
             view,
             "#routing-profile-form input[name='profile[name_suffix]'][value='unsaved-profile']"
           )
  end

  test "the parent save hook retains its settings section and makes expired submissions actionable",
       ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/instance?section=operations")
    expire(ctx.user)

    render_hook(view, "save_setting", %{
      "setting" => %{"key" => @key, "value" => "true", "revision" => "0"}
    })

    assert_prompt(view, "/configure/instance?section=operations")
    assert Settings.value!(@key) == false
  end

  test "password and authenticator sign-in returns to the originating editor", ctx do
    user = set_password(ctx.user)
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    conn = log_in_user(ctx.conn, authenticated_fixture(user))
    expire(user)
    {:ok, view, _} = live(conn, "/configure/routing?profile=new")
    view |> form("#routing-profile-form", profile: %{name_suffix: "retry"}) |> render_change()
    save_review(view)
    assert has_element?(view, "#review-verify-form #review-verify-code")
    assert Registry.intent("ixway/retry") == :error

    {path, target} = review_sign_in(view, "#review-verify-form a")
    {:ok, login, _} = live(conn, path)

    login_form =
      form(login, "#login_form_password",
        user: %{
          email: user.email,
          password: valid_user_password(),
          return_to: target
        }
      )

    render_submit(login_form)
    challenge = follow_trigger_action(login_form, conn)
    assert redirected_to(challenge) == ~p"/users/log-in/authenticator"
    {:ok, verify, _} = live(challenge, ~p"/users/log-in/authenticator")

    signed_in =
      verify
      |> form("#login-mfa-form", user: %{totp_code: MFA.code(secret)})
      |> submit_form(challenge)

    assert redirected_to(signed_in) == target
    {:ok, returned, _} = live(signed_in, target)
    refute has_element?(returned, "#reauthentication-required")
    assert has_element?(returned, "#routing-profile-setup")
  end

  test "a security administrator's expired privacy command asks for authentication", ctx do
    user = user_fixture(%{role: "security_admin"})
    conn = log_in_user(ctx.conn, user)
    {:ok, view, _} = live(conn, "/configure/data")
    before = Settings.value!("insights.min_group_size")
    expire(user)

    render_click(view, "insights_enterprise_posture", %{})
    assert_prompt(view, "/configure/data")
    assert Settings.value!("insights.min_group_size") == before
  end

  test "withdrawn roles do not masquerade as expired authentication", ctx do
    {:ok, view, _} = live(ctx.conn, "/configure/routing")
    Repo.update!(Ecto.Changeset.change(ctx.user, role: "member"))
    send(view.pid, :authorization_refresh)
    assert_redirect(view, "/me")
  end

  test "an enrolled account missing verification returns to sign-in with the originating editor",
       ctx do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^ctx.user.id),
      set: [mfa_verified_at: nil]
    )

    {:ok, view, _} = live(ctx.conn, "/configure/routing?profile=new")

    view
    |> form("#routing-profile-form", profile: %{name_suffix: "unverified"})
    |> render_change()

    save_review(view)
    assert has_element?(view, "#review-verify")
    review_sign_in(view, "#review-verify-sign-in")
    assert Registry.intent("ixway/unverified") == :error
  end

  defp review_sign_in(view, selector) do
    [path] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("a")
      |> LazyHTML.attribute("href")

    %{"return_to" => target} = URI.decode_query(URI.parse(path).query)
    assert path == UserAuth.login_path(target)
    assert target == UserAuth.safe_return_to(target)
    assert %URI{path: "/configure/routing", query: query} = URI.parse(target)
    assert %{"draft" => token} = URI.decode_query(query)
    assert Review.token?(token)
    {path, target}
  end

  defp assert_prompt(view, destination) do
    assert has_element?(view, "#reauthentication-required", "Changes were not saved")

    assert has_element?(
             view,
             "#reauthentication-sign-in[href='#{UserAuth.login_path(destination)}']",
             "Sign in again"
           )

    assert Process.alive?(view.pid)
  end

  # Durations render in their largest exact unit; posting stored milliseconds
  # beside that unit would state another value.
  defp durations, do: ~w(max_age_ms timeout_ms max_queue_age_ms)

  # Verified and last active twenty minutes ago: the window slides (ADR-0251).
  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end
end
