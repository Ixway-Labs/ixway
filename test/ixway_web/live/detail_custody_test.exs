defmodule IxwayWeb.DetailCustodyTest do
  @moduledoc """
  ADR-0214: the request, session, output and application detail pages admit a
  reader who is not org-wide only for rows in their own custody. A refused
  row is indistinguishable from a missing one, content follows `self_content`,
  and the decision is repeated on every authority check.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{AccessGrant, Scope, User}
  alias Ixway.AccountsFixtures
  alias Ixway.Execution.{App, Trace}
  alias Ixway.Gateway.Key
  alias Ixway.MyUsage
  alias Ixway.MyUsageFixtures, as: Fixtures
  alias Ixway.Observe.{Output, RequestRecord}
  alias Ixway.Repo
  alias IxwayWeb.AccessPolicy

  setup do
    project = Fixtures.project()
    alice = Fixtures.person(project, model: "alice-model", cost: "0.50")
    bob = Fixtures.person(project, model: "bob-model", cost: "2.00")
    shared = Fixtures.shared(project)
    %{project: project, alice: alice, bob: bob, shared: shared}
  end

  defp as(ctx, who), do: log_in_user(ctx.conn, Map.fetch!(ctx, who).user)

  defp self_content(person, value) do
    Repo.update!(Ecto.Changeset.change(Repo.get!(User, person.user.id), self_content: value))
  end

  defp output_id(person),
    do: Repo.one!(from o in Output, where: o.session_id == ^person.session_id, select: o.id)

  # What the reader is told when sent away, so a refusal can be compared with
  # a miss.
  defp refusal(ctx, who, path) do
    assert {:error, {kind, %{to: to, flash: flash}}} = live(as(ctx, who), path)
    assert kind in [:redirect, :live_redirect]
    {to, flash}
  end

  defp bind_app(person, name) do
    project_id = person.fixture.project.id
    now = DateTime.utc_now()

    app =
      Repo.insert!(%App{
        project_id: project_id,
        name: name,
        first_seen_at: now,
        last_seen_at: now
      })

    Repo.insert!(%Key{
      name: "service key #{name}",
      project_id: project_id,
      key_hash: :crypto.strong_rand_bytes(32),
      custody_kind: "service",
      service_custodian_user_id: person.user.id,
      application_id: app.id
    })

    trace = :crypto.strong_rand_bytes(16)

    Repo.insert!(%Trace{
      project_id: project_id,
      application_id: app.id,
      trace_id: trace,
      name: "#{name}-run",
      started_at: now,
      ended_at: now,
      status_code: 1
    })

    {app, Base.encode16(trace, case: :lower)}
  end

  describe "request detail" do
    test "my own request opens, with content withheld until self_content", ctx do
      id = hd(ctx.alice.ids)
      self_content(ctx.alice, false)

      {:ok, view, _} = live(as(ctx, :alice), ~p"/requests/#{id}")
      assert has_element?(view, "#request-status")
      view |> element("#tab-response") |> render_click()
      assert has_element?(view, "#content-not-disclosed")
      view |> element("#tab-raw") |> render_click()
      assert has_element?(view, "#raw-content-not-disclosed")
    end

    test "self_content discloses content on my own request", ctx do
      id = hd(ctx.alice.ids)
      self_content(ctx.alice, true)

      {:ok, view, _} = live(as(ctx, :alice), ~p"/requests/#{id}")
      view |> element("#tab-response") |> render_click()
      refute has_element?(view, "#content-not-disclosed")
      view |> element("#tab-raw") |> render_click()
      refute has_element?(view, "#raw-content-not-disclosed")
    end

    test "another member's, a shared key's and a missing request are the same answer", ctx do
      missing = refusal(ctx, :alice, ~p"/requests/#{Ecto.UUID.generate()}")
      assert {"/me", %{"error" => "This page is outside your permissions."}} = missing
      assert refusal(ctx, :alice, ~p"/requests/#{hd(ctx.bob.ids)}") == missing
      assert refusal(ctx, :alice, ~p"/requests/#{hd(ctx.shared.ids)}") == missing
      assert refusal(ctx, :alice, "/requests/not-a-uuid") == missing
    end

    test "revoking the project grant closes an open page", ctx do
      {:ok, view, _} = live(as(ctx, :alice), ~p"/requests/#{hd(ctx.alice.ids)}")
      Repo.delete_all(from g in AccessGrant, where: g.user_id == ^ctx.alice.user.id)
      send(view.pid, :authorization_refresh)
      assert_redirect(view)
    end

    test "withdrawing self_content closes a page that holds content", ctx do
      self_content(ctx.alice, true)
      {:ok, view, _} = live(as(ctx, :alice), ~p"/requests/#{hd(ctx.alice.ids)}")
      self_content(ctx.alice, false)
      send(view.pid, :authorization_refresh)
      assert_redirect(view)
    end
  end

  describe "session detail" do
    test "my own session opens as metadata, and in full with self_content", ctx do
      self_content(ctx.alice, false)
      {:ok, view, _} = live(as(ctx, :alice), ~p"/sessions/#{ctx.alice.session_id}")
      assert has_element?(view, "#session-metadata")
      assert has_element?(view, "#content-not-disclosed")
      assert has_element?(view, "#session-metadata-requests .masu-body .masu-row", "alice-model")
      refute has_element?(view, "#session-header")

      self_content(ctx.alice, true)
      {:ok, full, _} = live(as(ctx, :alice), ~p"/sessions/#{ctx.alice.session_id}")
      assert has_element?(full, "#session-header")
      refute has_element?(full, "#content-not-disclosed")
    end

    test "another member's session is a miss", ctx do
      missing = refusal(ctx, :alice, ~p"/sessions/#{Ecto.UUID.generate()}")
      assert {"/me", %{"error" => "This page is outside your permissions."}} = missing
      assert refusal(ctx, :alice, ~p"/sessions/#{ctx.bob.session_id}") == missing
      assert refusal(ctx, :alice, ~p"/sessions/#{ctx.shared.session_id}") == missing
    end

    test "a session with anyone else's request in it is refused whole", ctx do
      stray = hd(ctx.bob.ids)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^stray),
        set: [derived_session_id: ctx.alice.session_id]
      )

      assert MyUsage.session_projects(ctx.alice.scope, ctx.alice.session_id) == []
      assert {"/me", _} = refusal(ctx, :alice, ~p"/sessions/#{ctx.alice.session_id}")
      assert {"/me", _} = refusal(ctx, :bob, ~p"/sessions/#{ctx.alice.session_id}")
    end

    test "metadata mode ignores events and closes on revocation", ctx do
      self_content(ctx.alice, false)
      {:ok, view, _} = live(as(ctx, :alice), ~p"/sessions/#{ctx.alice.session_id}")

      assert render_hook(view, "inspect_request", %{"id" => hd(ctx.bob.ids)}) =~
               "session-metadata"

      refute render(view) =~ "bob-model"

      Repo.delete_all(from g in AccessGrant, where: g.user_id == ^ctx.alice.user.id)
      send(view.pid, :authorization_refresh)
      assert_redirect(view)
    end
  end

  describe "output detail" do
    test "my own output opens as metadata, and in full with self_content", ctx do
      id = output_id(ctx.alice)
      self_content(ctx.alice, false)

      {:ok, view, _} = live(as(ctx, :alice), ~p"/outputs/#{id}")
      assert has_element?(view, "#output-metadata")
      assert has_element?(view, "#content-not-disclosed")
      refute has_element?(view, "#output-identity")

      self_content(ctx.alice, true)
      {:ok, full, _} = live(as(ctx, :alice), ~p"/outputs/#{id}")
      assert has_element?(full, "#output-identity")
    end

    test "another member's output is a miss", ctx do
      missing = refusal(ctx, :alice, ~p"/outputs/#{Ecto.UUID.generate()}")
      assert {"/me", %{"error" => "This page is outside your permissions."}} = missing
      assert refusal(ctx, :alice, ~p"/outputs/#{output_id(ctx.bob)}") == missing
    end
  end

  describe "application runs" do
    test "a custodian without content access is not offered the repository dimension", ctx do
      {app, _trace} = bind_app(ctx.alice, "alice-app")
      project = ctx.project.id

      {:ok, view, html} =
        live(
          as(ctx, :alice),
          ~p"/applications/#{app.id}/runs?project=#{project}&work_repository=acme%2Fapp"
        )

      html = render(view) <> html
      assert html =~ ~s(id="filter-ignored-work_repository")
      refute html =~ ~s(name="work_repository[]")
    end

    test "the service custodian opens the app and a run; others get a miss", ctx do
      {app, trace} = bind_app(ctx.alice, "alice-app")
      project = ctx.project.id

      {:ok, runs, _} = live(as(ctx, :alice), ~p"/applications/#{app.id}/runs?project=#{project}")
      assert render(runs) =~ "alice-app"

      {:ok, run, _} =
        live(as(ctx, :alice), ~p"/applications/#{app.id}/runs/#{trace}?project=#{project}")

      assert render(run) =~ "alice-app-run"

      refused = refusal(ctx, :bob, ~p"/applications/#{app.id}/runs?project=#{project}")
      assert {"/me", %{"error" => "This page is outside your permissions."}} = refused

      missing =
        refusal(ctx, :bob, ~p"/applications/#{Ecto.UUID.generate()}/runs?project=#{project}")

      assert missing == refused

      assert refusal(ctx, :bob, ~p"/applications/#{app.id}/runs/#{trace}?project=#{project}") ==
               refused
    end

    test "the project must be the app's own", ctx do
      {app, _trace} = bind_app(ctx.alice, "alice-app")
      other = Fixtures.project()

      assert {"/me", _} =
               refusal(ctx, :alice, ~p"/applications/#{app.id}/runs?project=#{other.id}")
    end
  end

  describe "org-wide readers" do
    test "a full-dashboard reader opens anyone's rows with content, as before", ctx do
      owner =
        AccountsFixtures.user_fixture(%{
          role: "owner",
          people_read: true,
          content_read: true
        })

      conn = log_in_user(ctx.conn, owner)
      assert AccessPolicy.full_dashboard?(Scope.for_user(owner))

      {:ok, view, _} = live(conn, ~p"/requests/#{hd(ctx.bob.ids)}")
      view |> element("#tab-response") |> render_click()
      refute has_element?(view, "#content-not-disclosed")

      {:ok, session, _} = live(conn, ~p"/sessions/#{ctx.bob.session_id}")
      assert has_element?(session, "#session-header")

      {:ok, output, _} = live(conn, ~p"/outputs/#{output_id(ctx.bob)}")
      assert has_element?(output, "#output-identity")

      assert {:error, {_, %{to: "/requests", flash: %{"error" => "No such request."}}}} =
               live(conn, ~p"/requests/#{Ecto.UUID.generate()}")
    end

    test "the page-level predicate is untouched: a member only mounts, then the row decides",
         ctx do
      refute AccessPolicy.allowed?(IxwayWeb.RequestLive.Show, ctx.alice.scope)
      assert AccessPolicy.mountable?(IxwayWeb.RequestLive.Show, ctx.alice.scope)
      refute AccessPolicy.mountable?(IxwayWeb.RequestLive.Show, nil)
      refute AccessPolicy.mountable?(IxwayWeb.RequestLive.Index, ctx.alice.scope)

      refute AccessPolicy.full_dashboard?(ctx.alice.scope)
      assert :error = AccessPolicy.admit_detail(ctx.alice.scope, {:request, hd(ctx.bob.ids)})

      assert {:ok, %{content?: false}} =
               AccessPolicy.admit_detail(ctx.alice.scope, {:request, hd(ctx.alice.ids)})

      assert :error = AccessPolicy.admit_detail(nil, {:request, hd(ctx.alice.ids)})
    end
  end
end
