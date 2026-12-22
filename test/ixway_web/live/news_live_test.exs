defmodule IxwayWeb.NewsLiveTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.Scope
  alias Ixway.News.ReleaseWorker
  alias Ixway.Observe.{Ledger, Overview}
  alias Ixway.Repo

  # The overview process retains reconciled traffic across SQL sandbox rollbacks.
  setup do
    :ok = Overview.reconcile()
  end

  test "owners and operators have a linked, non-dismissible setup checklist", %{conn: conn} do
    for role <- ["owner", "operator", "finance", "member"] do
      user = user_fixture(%{role: role})
      {:ok, view, _} = live(log_in_user(conn, user), "/news")
      Tayori.Test.open_news(view)

      for selector <- ["#panel-setup", "#archive-setup"] do
        if role in ["owner", "operator"] do
          checklist = view |> element(selector) |> render()

          for path <- [
                "/configure/providers?new=provider&amp;tab=cloud",
                "/me/keys/connect",
                "/requests?mode=live"
              ] do
            assert checklist =~ ~s(href="#{path}"), "#{role}: #{path}"
          end

          refute checklist =~ "<button"
        else
          refute has_element?(view, selector)
        end
      end
    end
  end

  test "the bell counts unfinished steps and keeps them counted after the panel closes",
       %{conn: conn} do
    {:ok, view, _} = live(log_in_user(conn, user_fixture(%{role: "operator"})), "/me/findings")
    refute has_element?(view, "#notifications-bell[phx-mounted]")
    assert Tayori.Test.unread(view) == 3

    snapshot = Ixway.Gateway.Registry.snapshot()
    on_exit(fn -> Ixway.Gateway.Registry.restore(snapshot) end)

    :ok =
      Ixway.Gateway.Registry.put_backend(%Ixway.Gateway.Backend{
        id: "onboarding-cloud",
        provider: :anthropic,
        dialect: :anthropic,
        models: ["setup-model"]
      })

    Tayori.Test.open_news(view)
    assert Tayori.Test.unread(view) == 2
    Tayori.Test.close_news(view)
    assert Tayori.Test.unread(view) == 2
    assert has_element?(view, ~s(#product-news-open[aria-label*="2 setup steps remaining"]))
    refute has_element?(view, "#tayori-panel")
  end

  test "ordinary pages, the open panel and the archive count the same first-request progress", %{
    conn: conn
  } do
    key = Ixway.RoutingDecisionFixtures.key()
    Ixway.RoutingDecisionFixtures.seed(key, %{})
    assert Ledger.successful_client_request?()
    refute Overview.successful_client_request?()

    conn = log_in_user(conn, user_fixture(%{role: "operator"}))
    {:ok, view, _} = live(conn, "/me/findings")
    assert Tayori.Test.unread(view) == 2
    Tayori.Test.open_news(view)
    assert Tayori.Test.unread(view) == 2

    {:ok, archive, _} = live(conn, "/news")
    assert Tayori.Test.unread(archive) == 2
  end

  test "an installed release reaches every reader once, with independent unread state", %{
    conn: conn
  } do
    owner = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    version = Ixway.ReleaseVersion.current()
    link = Ixway.ReleaseVersion.changelog_url()

    assert :ok = ReleaseWorker.perform(%Oban.Job{})
    assert :ok = ReleaseWorker.perform(%Oban.Job{})
    assert Repo.aggregate(Tayori.Entry, :count) == 1

    {:ok, settings, _} = conn |> log_in_user(owner) |> live(~p"/configure/instance")

    assert has_element?(
             settings,
             ~s(a#settings-release-version[href="#{link}"][target="_blank"]),
             "v#{version}"
           )

    for user <- [owner, member] do
      {:ok, view, _} = conn |> log_in_user(user) |> live(~p"/news")
      setup_count = if user.role == "owner", do: 3, else: 0
      assert Tayori.Test.unread(view) == 1 + setup_count
      assert has_element?(view, ~s(#news-archive a[href="#{link}"]), "See what’s new")
      assert [%{title: title}] = Tayori.Test.open_news(view)
      assert title == "Ixway v#{version} is here"
      assert Tayori.Test.unread(view) == setup_count
      :ok = Tayori.Test.close_news(view)
      assert Tayori.Test.unread(view) == setup_count
    end

    next = "2027.1.0-nightly.3"
    next_link = Ixway.ReleaseVersion.changelog_url(next)

    assert next_link ==
             "https://github.com/Ixway-Labs/ixway/blob/main/CHANGELOG.md#202710-nightly3"

    {:ok, upgraded, _} = conn |> log_in_user(member) |> live(~p"/news")
    assert :ok = ReleaseWorker.announce(next, next_link)
    assert :ok = ReleaseWorker.perform(%Oban.Job{})
    :sys.get_state(upgraded.pid)
    assert Tayori.Test.unread(upgraded) == 1
    assert has_element?(upgraded, ~s(#news-archive a[href="#{next_link}"]))
    assert Repo.aggregate(Tayori.Entry, :count) == 2
  end

  test "dismissing an entry removes it from this account's panel, archive and unread count", %{
    conn: conn
  } do
    owner = user_fixture(%{role: "owner"})
    other = user_fixture(%{role: "member"})

    {:ok, entry} =
      Ixway.News.publish(Scope.for_user(owner), %{
        "title" => "Dismiss this update",
        "body" => "Update."
      })

    {:ok, archive, _} = live(log_in_user(conn, owner), ~p"/news")
    {:ok, panel, _} = live(log_in_user(conn, owner), ~p"/me/findings")
    Tayori.Test.open_news(panel)

    archive
    |> element("#news-archive-#{entry.id} button[phx-click=dismiss_notification]")
    |> render_click()

    refute has_element?(archive, "#news-archive-#{entry.id}")
    refute has_element?(panel, "#tayori-entry-#{entry.id}")
    {:ok, again, _} = live(log_in_user(conn, owner), ~p"/news")
    refute has_element?(again, "#news-archive-#{entry.id}")
    {:ok, another, _} = live(log_in_user(conn, other), ~p"/news")
    assert has_element?(another, "#news-archive-#{entry.id}")
    assert Tayori.Test.unread(another) == 1
  end

  test "the bell shows the exact unread count beyond the panel's count limit", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    scope = Scope.for_user(user)
    attrs = %{"title" => "Release note", "body" => "Available now."}

    for i <- 1..100,
        do: {:ok, _} = Ixway.News.publish(scope, %{attrs | "title" => "Release #{i}"})

    {:ok, view, _} = live(log_in_user(conn, user), "/news")
    assert Tayori.Test.unread(view) == 103

    {:ok, _} = Ixway.News.publish(scope, attrs)
    :sys.get_state(view.pid)
    assert Tayori.Test.unread(view) == 104
    view |> element("#product-news-open") |> render_click()
    assert Tayori.Test.unread(view) == 3
  end

  test "only a currently authorized instance operator publishes, and a targeted entry stays private",
       %{conn: conn} do
    owner = user_fixture(%{role: "owner"})
    reader = user_fixture(%{role: "member"})

    attrs = %{
      "title" => "Private feature",
      "body" => "This feature is ready.",
      "segments" => ["user:#{reader.id}"]
    }

    assert {:error, :forbidden} = Ixway.News.publish(Scope.for_user(reader), attrs)
    refute Repo.exists?(Tayori.Entry)
    assert {:ok, entry} = Ixway.News.publish(Scope.for_user(owner), attrs)
    assert entry.author == %{"type" => "human", "id" => to_string(owner.id)}

    assert [] ==
             Tayori.news(
               IxwayWeb.NewsResolver.resolve_reader(%{
                 assigns: %{current_scope: Scope.for_user(owner)}
               })
             )

    {:ok, view, _} = conn |> log_in_user(reader) |> live(~p"/news")
    assert has_element?(view, ".tayori-entry-title", "Private feature")
    refute has_element?(view, "#publish-news")
    assert Tayori.Test.unread(view) == 1
    assert [%{title: "Private feature"}] = Tayori.Test.open_news(view)
    assert Tayori.Test.unread(view) == 0
  end

  test "an authorized deployment publisher does not require a human account" do
    assert {:ok, entry} =
             Ixway.News.publish(Ixway.Access.deployment_operator(), %{
               "title" => "System maintenance",
               "body" => "A scheduled maintenance notice.",
               "segments" => ["edition:cloud"]
             })

    assert entry.author == %{"type" => "system", "id" => nil}
    assert entry.segments == ["edition:cloud"]
  end

  test "a frozen installation preserves an existing schedule and refuses publication" do
    scope = Scope.for_user(user_fixture(%{role: "owner"}))
    time = DateTime.add(DateTime.utc_now(), 1, :day) |> DateTime.to_iso8601()
    attrs = %{"title" => "Before freeze", "body" => "Maintenance", "published_at" => time}
    {:ok, entry} = Ixway.News.publish(scope, attrs)
    old = Application.get_env(:ixway, :demo_runtime)
    on_exit(fn -> Application.put_env(:ixway, :demo_runtime, old) end)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})

    assert {:error, :forbidden} = Ixway.News.publish(scope, attrs)
    assert {:error, :forbidden} = Ixway.News.cancel(scope, entry.id, time)
    assert {:error, :forbidden} = Ixway.News.reschedule(scope, entry.id, time, time)
    assert Repo.get!(Tayori.Entry, entry.id).published_at == entry.published_at
  end

  test "a stale owner scope cannot publish after authority is withdrawn" do
    owner = user_fixture(%{role: "owner"})
    scope = Scope.for_user(owner)

    Repo.update!(
      Ecto.Changeset.change(owner, role: "member", access_version: owner.access_version + 1)
    )

    assert {:error, :forbidden} =
             Ixway.News.publish(scope, %{"title" => "Forbidden", "body" => "No."})

    refute Repo.exists?(Tayori.Entry)
  end

  test "an audience change clears a cached panel entry before its next interaction" do
    user = user_fixture(%{role: "member"})
    scope = Scope.for_user(user)
    reader = IxwayWeb.NewsResolver.resolve_reader(%{assigns: %{current_scope: scope}})
    old_reader = %{reader | segments: ["withdrawn-audience"]}

    state = %{
      Tayori.Panel.new(old_reader)
      | open: true,
        entry: %Tayori.Entry{id: Ecto.UUID.generate()}
    }

    socket = %Phoenix.LiveView.Socket{
      view: IxwayWeb.NewsLive,
      assigns: %{__changed__: %{}, current_scope: scope, tayori: state, entries: [state.entry]}
    }

    refreshed_socket = IxwayWeb.NewsResolver.refresh(socket)
    assert refreshed_socket.assigns.entries == []
    refute refreshed_socket.assigns.can_publish
    refreshed = refreshed_socket.assigns.tayori
    assert refreshed.reader == reader
    refute refreshed.open
    assert refreshed.entry == nil
    assert refreshed.entries == []
  end

  test "a publisher who loses authority drops scheduled notices while keeping the same audience" do
    user = user_fixture(%{role: "member"})
    scope = Scope.for_user(user)
    reader = IxwayWeb.NewsResolver.resolve_reader(%{assigns: %{current_scope: scope}})

    socket = %Phoenix.LiveView.Socket{
      view: IxwayWeb.NewsLive,
      assigns: %{
        __changed__: %{},
        current_scope: scope,
        tayori: Tayori.Panel.new(reader),
        can_publish: true,
        preview: %Tayori.Entry{},
        scheduled: [%Tayori.Entry{}]
      }
    }

    refreshed = IxwayWeb.NewsResolver.refresh(socket)
    refute refreshed.assigns.can_publish
    assert refreshed.assigns.preview == nil
    assert refreshed.assigns.scheduled == []
  end

  test "scheduling keeps an entry out of the feed and queues its announcement atomically" do
    owner = user_fixture(%{role: "owner"})
    at = DateTime.add(DateTime.utc_now(), 3600, :second)

    assert {:ok, entry} =
             Ixway.News.publish(Scope.for_user(owner), %{
               "title" => "Later",
               "body" => "Scheduled.",
               "published_at" => DateTime.to_iso8601(at)
             })

    assert DateTime.compare(entry.published_at, at) == :eq
    assert Tayori.news(%Tayori.Reader{id: "user:#{owner.id}"}) == []
    assert Repo.exists?(from(j in Oban.Job, where: j.worker == "Tayori.Worker"))
  end

  test "reviewing schedules nothing and only the publisher can withdraw a future notice", %{
    conn: conn
  } do
    owner = user_fixture(%{role: "owner"})
    other = user_fixture(%{role: "owner"})
    member = user_fixture(%{role: "member"})
    {:ok, view, _} = live(log_in_user(conn, owner), "/news")
    at = DateTime.add(DateTime.utc_now(), 1, :day) |> DateTime.to_iso8601()

    view
    |> form("#publish-news",
      news: %{title: "Maintenance window", body: "**Drain** the gateway.", published_at: at}
    )
    |> render_submit()

    assert has_element?(view, "#news-preview strong", "Drain")
    assert has_element?(view, "#news-preview", "All signed-in readers")
    refute Repo.exists?(Tayori.Entry)
    view |> element("#confirm-publish-news") |> render_click()
    assert has_element?(view, "#scheduled-news", "Maintenance window")
    refute has_element?(view, "#news-archive", "Maintenance window")

    [entry] = Ixway.News.scheduled(Scope.for_user(owner), 10)
    assert [] == Ixway.News.scheduled(Scope.for_user(other), 10)
    assert [] == Ixway.News.scheduled(Scope.for_user(member), 10)
    assert {:error, _} = Ixway.News.cancel(Scope.for_user(other), entry.id, at)
    assert {:error, _} = Ixway.News.cancel(Scope.for_user(member), entry.id, at)

    assert {:error, _} =
             Ixway.News.cancel(
               Scope.for_user(owner),
               entry.id,
               DateTime.to_iso8601(DateTime.utc_now())
             )

    later = DateTime.add(entry.published_at, 1, :day)

    assert {:ok, _} =
             Ixway.News.reschedule(
               Scope.for_user(owner),
               entry.id,
               at,
               DateTime.to_iso8601(later)
             )

    assert {:error, _} = Ixway.News.cancel(Scope.for_user(owner), entry.id, at)
    assert DateTime.compare(Repo.get!(Tayori.Entry, entry.id).published_at, later) == :eq

    {:ok, view, _} = live(log_in_user(conn, owner), "/news")
    view |> element("#scheduled-news button[phx-click=cancel_news]") |> render_click()
    refute Repo.get(Tayori.Entry, entry.id)

    assert :ok =
             Tayori.Jobs.perform(Tayori.Config.get(), %{
               "job" => "announce",
               "entry_id" => entry.id
             })

    refute has_element?(view, "#news-archive", "Maintenance window")
  end

  test "the palette is available to a member and finds only permitted settings", %{conn: conn} do
    member = user_fixture(%{role: "member"})
    {:ok, view, _} = conn |> log_in_user(member) |> live(~p"/news")
    actions = Jumon.Test.actions(view, id: "platform-commands")
    assert Enum.any?(actions, &(&1["name"] == "Notifications"))
    refute Enum.any?(actions, &String.starts_with?(&1["id"], "page:cfg_"))

    refute Enum.any?(
             Jumon.Test.search(view, "retention", id: "platform-commands"),
             &(&1["source"] == "settings")
           )

    config =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#platform-commands")
      |> LazyHTML.attribute("data-config")
      |> hd()
      |> Jason.decode!()

    assert config["history"] == "off"
  end
end
