defmodule IxwayWeb.SubscriptionPoolsTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Ixway.Fleet.{SubscriptionPools, Traffic}
  alias Ixway.Gateway.{InFlight, Registry, Subscription, SubscriptionQuota}
  alias Ixway.Operator.{Connections, GatewayConfig, Settings, SettingsCache}
  alias Ixway.Operator.SubscriptionPools, as: PoolConfig
  alias IxwayWeb.ConfigureReview
  setup :register_and_log_in_user

  setup context do
    original = Application.get_env(:ixway, Ixway.Gateway)
    rows = :ets.lookup(SettingsCache.table(), "gateway.topology")
    :ets.delete(SettingsCache.table(), "gateway.topology")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [],
      aliases: [],
      intents: [],
      baseline: nil
    )

    Registry.reload()

    connections =
      Map.get(context, :subscriptions, [
        {"pool-a", "openai", "same"},
        {"pool-b", "openai", "same"}
      ])

    for {id, provider, model} <- connections do
      assert {:ok, _} =
               Connections.add_provider(
                 %{
                   "id" => id,
                   "provider" => provider,
                   "dialect" => "openai_chat",
                   "engine" => "cloud",
                   "models" => model,
                   "base_url" => "https://example.invalid",
                   "auth" => "new_secret",
                   "auth_scheme" => "bearer",
                   "credential" => "synthetic-pool-fixture",
                   "subscription_quota" => "optional"
                 },
                 nil
               )

      assert {:ok, _} =
               Connections.save_models(
                 [%{"backend" => id, "model" => model, "class" => "standard"}],
                 nil
               )
    end

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Enum.each(rows, &:ets.insert(SettingsCache.table(), &1))
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp params(name \\ "ixway/security") do
    %{
      "name" => name,
      "label" => "Security Codex",
      "type" => "openai:subscription",
      "scope" => "organization",
      "members" => ["pool-a", "pool-b"],
      "models" => ["same"],
      "model_selection" => "selected",
      "capability" => "standard",
      "objective" => "remaining_quota",
      "window" => "limiting",
      "mode" => "enforce",
      "pin" => "false"
    }
  end

  for {title, connections} <- [
        {"No subscriptions connected", []},
        {"One more subscription needed", [{"only", "openai", "one"}]},
        {"No compatible subscriptions yet",
         [{"first", "openai", "one"}, {"second", "openai", "two"}]},
        {"No compatible subscriptions yet",
         [{"first", "openai", "one"}, {"second", "anthropic", "one"}]}
      ] do
    @tag subscriptions: connections
    @title title
    test "pool guidance with #{inspect(connections)}", %{conn: conn} do
      {:ok, view, _} = live(conn, "/configure/providers?tab=pools")
      assert has_element?(view, "#pool-new[disabled]")
      assert has_element?(view, "#subscription-pool-hint", @title)

      assert has_element?(
               view,
               "#subscription-pool-hint a[href='/configure/providers']",
               "Manage subscriptions"
             )

      refute has_element?(view, "#subscription-pool-form")
    end
  end

  test "pool creation, edit and delete use the shared review", %{conn: conn} do
    {:ok, view, _} = live(conn, "/configure/providers?tab=pools")
    view |> element("#pool-new") |> render_click()
    view |> element("#pool-members-all") |> render_click()
    assert has_element?(view, "#pool-members option[selected]", "pool-a")
    assert has_element?(view, "#pool-members option[selected]", "pool-b")
    view |> element("#pool-members-none") |> render_click()
    refute has_element?(view, "#pool-members option[selected]")

    view
    |> form("#subscription-pool-form", pool: Map.drop(params(), ["models"]))
    |> render_change()

    view |> form("#subscription-pool-form", pool: params()) |> render_submit()
    assert GatewayConfig.editable()["intents"] == []
    assert has_element?(view, "#review-bar")
    ConfigureReview.save_review(view)
    assert [pool] = GatewayConfig.editable()["intents"]
    assert pool["subscription_pool"]["scope"] == "organization"
    assert pool["strategy"]["opts"]["objective"] == "remaining_quota"
    assert length(pool["targets"]) == 2
    view |> element("#subscription-pool-list button", "Security Codex") |> render_click()

    view
    |> form("#subscription-pool-form", pool: %{params() | "members" => ["pool-a"]})
    |> render_submit()

    ConfigureReview.save_review(view)
    assert [pool] = GatewayConfig.editable()["intents"]
    assert [%{"backend" => "pool-a"}] = pool["targets"]
    view |> element("#pool-delete") |> render_click()
    ConfigureReview.save_review(view)
    assert GatewayConfig.editable()["intents"] == []
  end

  test "subscription ownership stages without writing and saves through current authority", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _} = live(conn, "/configure/providers")
    view |> element("#subscription-owner-list button", "pool-a") |> render_click()

    view
    |> form("#subscription-owner-form",
      owner: %{"user_id" => user.id, "reserve_percent" => "25", "window" => "weekly"}
    )
    |> render_submit()

    assert get_in(GatewayConfig.editable(), ["subscription_owners", "pool-a"]) == nil
    ConfigureReview.save_review(view)
    policy = get_in(GatewayConfig.editable(), ["subscription_owners", "pool-a"])

    assert policy == %{"user_id" => user.id, "reserve_percent" => 25.0, "window" => "weekly"}
  end

  test "the model picker and staged pool require every member to serve each model", %{conn: conn} do
    document = GatewayConfig.editable()

    backends =
      Enum.map(document["backends"], fn backend ->
        if backend["id"] == "pool-a",
          do: Map.put(backend, "models", ["same", "special"]),
          else: backend
      end)

    assert {:ok, _} = Settings.put("gateway.topology", Map.put(document, "backends", backends))
    {:ok, view, _} = live(conn, "/configure/providers?tab=pools")
    view |> element("#pool-new") |> render_click()
    view |> element("#pool-members-all") |> render_click()
    assert has_element?(view, "#pool-automatic-models", "1 shared model currently")

    view
    |> form("#subscription-pool-form", pool: Map.drop(params(), ["models"]))
    |> render_change()

    assert has_element?(view, "#pool-models", "same")
    refute has_element?(view, "#pool-models", "special")
    assert has_element?(view, "#pool-models-help", "every selected subscription")

    attributes = %{params() | "models" => ["same", "special"]}
    assert {:error, message} = PoolConfig.profile(GatewayConfig.editable(), attributes, nil)
    assert message =~ "every member"
    assert GatewayConfig.editable()["intents"] == []

    # A single-member pool may deliberately expose that member's special access.
    assert {:ok, _} =
             Connections.save_models(
               [%{"backend" => "pool-a", "model" => "special", "class" => "standard"}],
               nil
             )

    assert {:ok, profile} =
             PoolConfig.profile(
               GatewayConfig.editable(),
               %{attributes | "members" => ["pool-a"]},
               nil
             )

    assert Enum.map(profile["targets"], & &1["model"]) == ["same", "special"]
  end

  test "pool scopes identify the owning person and team", %{conn: conn, user: user} do
    {:ok, team} = Ixway.Org.create_unit(%{name: "Security", kind: "team"})
    document = GatewayConfig.editable()

    pools =
      for {name, scope, owner} <- [
            {"organization", "organization", nil},
            {"team", "team", team.id},
            {"person", "user", user.id}
          ] do
        attributes =
          params("ixway/" <> name)
          |> Map.merge(%{"scope" => scope, "scope_id" => owner})

        assert {:ok, profile} = PoolConfig.profile(document, attributes, nil)
        profile
      end

    assert {:ok, _} = Settings.put("gateway.topology", Map.put(document, "intents", pools))
    {:ok, view, _} = live(conn, "/configure/providers?tab=pools")
    assert has_element?(view, "#subscription-pool-list", "Organization")
    assert has_element?(view, "#subscription-pool-list", "Team · #{team.path}")
    assert has_element?(view, "#subscription-pool-list", "Person · #{user.email}")
  end

  test "connection aliases count as one independent account in the map and detail", %{conn: conn} do
    document = GatewayConfig.editable()

    backends =
      Enum.map(document["backends"], fn backend ->
        put_in(backend, ["subscription", "owner_id"], "shared-allowance")
      end)

    document = Map.put(document, "backends", backends)
    assert {:ok, profile} = PoolConfig.profile(document, params(), nil)
    assert {:ok, _} = Settings.put("gateway.topology", Map.put(document, "intents", [profile]))
    {:ok, a} = Registry.backend("pool-a")

    SubscriptionQuota.put(a.id, Subscription.identity(a), %{
      "observed_at" => System.system_time(:second),
      "source" => "fixture",
      "windows" => [%{"name" => "weekly", "used_percent" => 20, "reset_at" => nil}]
    })

    {:ok, view, _} = live(conn, "/gateway")
    pool_id = SubscriptionPools.id(profile["name"])
    assert has_element?(view, "#traffic-node-#{pool_id}", "1 account")
    refute has_element?(view, "#traffic-node-#{pool_id}", "2 accounts")
    assert has_element?(view, "#traffic-node-#{pool_id}", "Quota unknown")
    view |> element("#traffic-node-#{pool_id}") |> render_click()

    assert has_element?(
             view,
             "#traffic-pool-quota-coverage",
             "0 / 1 independent account measured"
           )

    assert has_element?(view, "#traffic-pool-detail", "Organization pool")
    assert has_element?(view, "#traffic-pool-members", "pool-a")
    assert has_element?(view, "#traffic-pool-members", "pool-b")

    # Quota is shown as used of limit on the shared meter, never as remaining.
    view |> element(~s(#traffic-pool-members button[phx-value-id="pool-a"])) |> render_click()
    assert has_element?(view, "#traffic-member-quota-window-0 [data-reading]", "20.0% used")
    refute has_element?(view, "#traffic-member-quota", "remaining")
  end

  test "connection owner edits reject stale revisions and revoked configuration authority", %{
    scope: scope,
    user: user
  } do
    assert PoolConfig.options(nil) == %{users: [], teams: []}
    document = GatewayConfig.editable()
    revision = PoolConfig.owner_revision(document, "pool-a")
    policy = %{"user_id" => user.id, "reserve_percent" => 30, "window" => "weekly"}
    assert {:ok, _} = PoolConfig.put_owner(scope, "pool-a", policy, revision)

    assert {:error, :stale_revision} =
             PoolConfig.put_owner(scope, "pool-a", %{policy | "reserve_percent" => 40}, revision)

    revision = PoolConfig.owner_revision(Connections.stored_document(), "pool-a")
    Ixway.Repo.update!(Ecto.Changeset.change(user, role: "member"))
    assert PoolConfig.options(scope) == %{users: [], teams: []}
    assert {:error, _} = PoolConfig.put_owner(scope, "pool-a", nil, revision)
    assert get_in(Connections.stored_document(), ["subscription_owners", "pool-a"]) == policy
  end

  test "a pool breaks out connections and retains focus while inspecting members and switching display",
       %{conn: conn} do
    pool_id = install_pool()
    {:ok, view, _} = live(conn, "/gateway")
    refute has_element?(view, "#traffic-node-pool-a")

    assert has_element?(
             view,
             "#traffic-node-#{pool_id}[aria-expanded=false][href='#']"
           )

    view |> element("#traffic-node-#{pool_id}") |> render_click()
    assert has_element?(view, "#traffic-map[data-pool='ixway/security']")
    assert has_element?(view, "#traffic-node-#{pool_id}[aria-expanded=true]")
    assert has_element?(view, "#traffic-node-pool-a.traffic-connection")
    edges = Hakushi.Test.edges(view, "traffic-map")
    assert Enum.any?(edges, &(&1.source == "gateway" && &1.target == "destination:" <> pool_id))

    assert Enum.any?(edges, fn edge ->
             edge.source == "destination:" <> pool_id && edge.source_handle == "members" &&
               edge.target == "destination:pool-a"
           end)

    assert has_element?(view, "#traffic-node-pool-b.traffic-connection")
    assert has_element?(view, "#traffic-pool-focus", "2 backends")
    assert has_element?(view, "#traffic-pool-live", "Live")

    view |> element("#traffic-node-pool-a") |> render_click()
    assert has_element?(view, "#destination-detail", "pool-a")
    assert has_element?(view, "#traffic-map[data-pool='ixway/security']")
    view |> element("#traffic-display-list") |> render_click()
    assert has_element?(view, "#traffic-destinations", "pool-a")
    assert has_element?(view, "#traffic-destinations", "pool-b")
    view |> element("#traffic-display-map") |> render_click()
    assert has_element?(view, "#traffic-node-pool-a")

    view |> element("#traffic-overview") |> render_click()
    refute has_element?(view, "#traffic-pool-focus")
    refute has_element?(view, "#traffic-node-pool-a")
    assert has_element?(view, "#traffic-node-#{pool_id}[aria-expanded=false]")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    view |> element("#traffic-filter-local") |> render_click()
    refute has_element?(view, "#traffic-pool-focus")
    assert has_element?(view, "#traffic-empty")
  end

  test "expanded branches follow real member activity, freeze when paused and refresh on resume",
       %{conn: conn} do
    pool_id = install_pool()
    {:ok, view, _} = live(conn, "/gateway")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    refute flowing?(view, "traffic-edge-pool-a")
    refute flowing?(view, "traffic-edge-pool-b")

    lease = InFlight.checkout("pool-a")
    on_exit(fn -> InFlight.checkin(lease) end)
    send(view.pid, :refresh)
    render(view)
    assert flowing?(view, "traffic-edge-pool-a")
    assert has_element?(view, "#traffic-node-pool-a", "1 in flight")
    refute flowing?(view, "traffic-edge-pool-b")

    view |> element("#traffic-pause") |> render_click()
    InFlight.checkin(lease)
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, "#traffic-pool-live", "Paused")
    assert has_element?(view, "#traffic-node-pool-a", "1 in flight")

    send(Traffic, {:gateway_request, %{backend_id: "pool-b", ttft_ms: 15}})
    assert {:ok, _} = Traffic.snapshot()
    view |> element("#traffic-pause") |> render_click()
    assert has_element?(view, "#traffic-node-pool-a", "0 in flight")
    refute flowing?(view, "traffic-edge-pool-a")
    assert flowing?(view, "traffic-edge-pool-b")
    assert has_element?(view, "#traffic-node-pool-b", "1 settled / 60s")
    assert has_element?(view, "#traffic-map-desc", "Backend activity includes all routes")
  end

  test "returning to the overview is a read interaction after sign-in assurance expires", %{
    conn: conn,
    user: user
  } do
    pool_id = install_pool()
    conn = log_in_user(conn, user, token_method: "magic_link")
    {:ok, view, _} = live(conn, "/gateway")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    assert has_element?(view, "#traffic-pool-focus")
    view |> element("#traffic-overview") |> render_click()
    refute has_element?(view, "#traffic-pool-focus")
    assert has_element?(view, "#traffic-node-#{pool_id}[aria-expanded=false]")
    refute render(view) =~ "Sign in again before saving changes"
    assert IxwayWeb.AccessPolicy.read_interaction?(IxwayWeb.TrafficLive, "overview")
  end

  test "removing a focused pool returns to the current destination overview", %{conn: conn} do
    pool_id = install_pool()
    {:ok, view, _} = live(conn, "/gateway")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    document = Map.put(GatewayConfig.editable(), "intents", [])
    assert {:ok, _} = Settings.put("gateway.topology", document)
    send(view.pid, :refresh)
    render(view)
    refute has_element?(view, "#traffic-pool-focus")
    assert has_element?(view, "#traffic-node-pool-a")
    assert has_element?(view, "#traffic-node-pool-b")
    refute has_element?(view, "#traffic-node-#{pool_id}")
  end

  test "100 subscriptions collapse to one pool with bounded member paging and missing quota coverage",
       %{conn: conn} do
    base = hd(Registry.backends()) |> Map.from_struct()
    backends = for n <- 1..100, do: %{base | id: "scaled-#{n}"}
    targets = Enum.map(backends, &%{backend: &1.id, model: "same"})

    profile = %{
      name: "ixway/scaled",
      display_name: "Security subscriptions",
      capability: :standard,
      targets: targets,
      subscription_pool: %{
        "type" => "openai:subscription",
        "scope" => "organization",
        "scope_id" => nil
      },
      strategy: {Ixway.Gateway.Routing.Pool, []}
    }

    :ets.delete(SettingsCache.table(), "gateway.topology")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: backends,
      aliases: [],
      intents: [profile]
    )

    Registry.reload()
    {:ok, a} = Registry.backend("scaled-1")

    SubscriptionQuota.put(a.id, Subscription.identity(a), %{
      "observed_at" => System.system_time(:second),
      "source" => "fixture",
      "windows" => [%{"name" => "weekly", "used_percent" => 20, "reset_at" => nil}]
    })

    {:ok, view, _} = live(conn, "/gateway")
    assert view |> element("#traffic-map .traffic-node") |> render() =~ "Security subscriptions"
    pool_id = SubscriptionPools.id("ixway/scaled")
    assert has_element?(view, "#traffic-node-#{pool_id}", "Quota 20.0% used, partial")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    assert has_element?(view, "#traffic-pool-quota [data-reading]", "20.0% used")

    assert has_element?(
             view,
             "#traffic-pool-quota-coverage",
             "1 / 100 independent accounts measured"
           )

    assert has_element?(view, "#traffic-pool-members")
    assert has_element?(view, "#traffic-manage-pool")
    assert has_element?(view, "#traffic-node-scaled-1")
    assert has_element?(view, "#traffic-map-page", "1 / 17 · 100 backends")

    assert Enum.count(
             view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query(".traffic-connection")
           ) == 6

    view |> element("#traffic-page-next") |> render_click()
    assert has_element?(view, "#traffic-map-page", "2 / 17")
    refute has_element?(view, "#traffic-node-scaled-1")
    send(view.pid, :refresh)
    render(view)
    assert has_element?(view, "#traffic-map-page", "2 / 17")
    view |> element("#traffic-node-#{pool_id}") |> render_click()
    assert has_element?(view, "#traffic-map-page", "2 / 17")
    view |> element("#traffic-page-previous") |> render_click()
    assert has_element?(view, "#traffic-node-scaled-1")
  end

  test "sixty pools keep six compact destinations in a fixed-height map as live activity changes",
       %{conn: conn} do
    install_pools(60)
    {:ok, view, _} = live(conn, "/gateway")
    assert has_element?(view, ".ix-traffic-viewport[style='height: 544px']")
    assert has_element?(view, "#traffic-search-count", "60 destinations")
    assert has_element?(view, "#traffic-map-page", "1 / 10")
    assert length(map_ids(view)) == 6
    view |> element("#traffic-page-next") |> render_click()
    ids = map_ids(view)
    assert length(ids) == 6
    assert has_element?(view, "#traffic-map-page", "2 / 10")
    lease = InFlight.checkout("pool-a")
    on_exit(fn -> InFlight.checkin(lease) end)
    send(view.pid, :refresh)
    render(view)
    assert map_ids(view) == ids
    assert has_element?(view, "#traffic-map-page", "2 / 10")
    assert has_element?(view, ".ix-traffic-viewport[style='height: 544px']")
    assert has_element?(view, "#traffic-map .traffic-node title", "1 in flight")
    view |> element("#traffic-page-previous") |> render_click()
    assert has_element?(view, ".ix-traffic-viewport[style='height: 544px']")
  end

  test "pool search finds names, product, scope and profile and returns from inspection without changing configuration",
       %{conn: conn, user: user} do
    install_pools(60)
    document = GatewayConfig.editable()
    {:ok, view, _} = live(log_in_user(conn, user, token_method: "magic_link"), "/gateway")
    search(view, "  ENGINEERING · POOL 47  ")
    assert has_element?(view, "#traffic-search-count", "1 match")
    assert length(map_ids(view)) == 1
    id = SubscriptionPools.id("ixway/team-47")
    view |> element("#traffic-node-#{id}") |> render_click()
    assert has_element?(view, "#traffic-pool-focus", "Engineering · pool 47")
    refute has_element?(view, "#traffic-destination-search")
    view |> element("#traffic-overview") |> render_click()
    assert has_element?(view, "#traffic-destination-query[value='ENGINEERING · POOL 47']")
    assert length(map_ids(view)) == 1
    search(view, "openai:subscription")
    assert has_element?(view, "#traffic-search-count", "60 matches")
    search(view, "organization")
    assert has_element?(view, "#traffic-search-count", "60 matches")
    search(view, "ixway/team-47")
    assert length(map_ids(view)) == 1
    assert has_element?(view, "#traffic-node-#{id}")
    view |> element("#traffic-display-list") |> render_click()
    assert has_element?(view, "#traffic-destinations", "Engineering · pool 47")
    search(view, "no-match")
    assert has_element?(view, "#traffic-empty", "No destinations match")
    view |> element("#traffic-clear-search") |> render_click()
    assert has_element?(view, "#traffic-search-count", "60 destinations")
    assert has_element?(view, "#traffic-destination-query[value='']")
    assert has_element?(view, "#traffic-map-page", "1 / 10")
    assert GatewayConfig.editable() == document
  end

  test "pool cards grow when a filter leaves room and stack without overlap on a full page", %{
    conn: conn
  } do
    install_pools(6)
    {:ok, view, _} = live(conn, "/gateway")

    cards = fn ->
      Enum.filter(Hakushi.Test.nodes(view, "traffic-map"), &(&1.type == "destination"))
    end

    stacked = Enum.sort_by(cards.(), & &1.y)
    assert length(stacked) == 6

    for [above, below] <- Enum.chunk_every(stacked, 2, 1, :discard) do
      assert above.x == below.x
      assert above.y + above.height < below.y
    end

    search(view, "Engineering · pool 01")
    assert [single] = cards.()
    assert single.width > hd(stacked).width
    assert single.height > hd(stacked).height
  end

  defp flowing?(view, id),
    do: Enum.any?(Hakushi.Test.edges(view, "traffic-map"), &(&1.id == id and &1.animated))

  defp search(view, query),
    do: view |> form("#traffic-destination-search", %{query: query}) |> render_change()

  defp map_ids(view),
    do:
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#traffic-map .traffic-node")
      |> LazyHTML.attribute("id")

  defp install_pools(count) do
    document = GatewayConfig.editable()

    profiles =
      for n <- 1..count do
        number = n |> Integer.to_string() |> String.pad_leading(2, "0")

        values =
          params("ixway/team-#{number}") |> Map.put("label", "Engineering · pool #{number}")

        assert {:ok, profile} = PoolConfig.profile(document, values, nil)
        profile
      end

    assert {:ok, _} = Settings.put("gateway.topology", Map.put(document, "intents", profiles))
  end

  defp install_pool do
    document = GatewayConfig.editable()
    assert {:ok, profile} = PoolConfig.profile(document, params(), nil)
    assert {:ok, _} = Settings.put("gateway.topology", Map.put(document, "intents", [profile]))
    SubscriptionPools.id(profile["name"])
  end
end
