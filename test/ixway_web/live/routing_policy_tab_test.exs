defmodule IxwayWeb.RoutingPolicyTabTest do
  @moduledoc """
  Gateway › Routing › Routing policy (ADR-0249 decision 6): one collapsed
  entry per policy with its counts, inheritance tree and a bounded preview of
  its keys, a focused policy's paged and filtered keys, Find, how a key is
  routed and editing a level's default through the review bar. And Routing ›
  Advanced (decision 7), which holds the overrides of profile options with
  the profiles they reach.

  `async: false`: it reloads the gateway registry and writes the settings
  cache.
  """

  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  import Ecto.Query

  alias Ixway.Accounts.Scope
  alias Ixway.Admin
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.{Connections, Settings, SettingsCache}
  alias Ixway.Org
  alias Ixway.Org.{Principal, PrincipalIdentity, Unit}
  alias Ixway.Org.RoutingPolicy, as: Projection
  alias Ixway.Repo
  alias IxwayWeb.Configure.RoutingPolicyChange
  alias IxwayWeb.Configure.RoutingPolicyTab, as: Tab
  alias IxwayWeb.ConfigureReview

  @path "/configure/routing?tab=policy"

  setup :register_and_log_in_owner

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    saved = :ets.lookup(SettingsCache.table(), "gateway.topology")

    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    :ets.delete(SettingsCache.table(), "gateway.topology")
    Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Enum.each(saved, &:ets.insert(SettingsCache.table(), &1))
      SettingsCache.delete("routing.stage.confidence_threshold")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert {:ok, _} =
             Connections.add_provider(
               %{
                 "id" => "policy-local",
                 "models" => "fast",
                 "engine" => "local",
                 "dialect" => "openai_chat",
                 "base_url" => "http://localhost:1",
                 "auth" => "none"
               },
               nil
             )

    assert {:ok, _} =
             Connections.save_models(
               [%{"backend" => "policy-local", "model" => "fast", "class" => "standard"}],
               nil
             )

    for {name, module} <- [
          {"ixway/org", "Ixway.Gateway.Routing.Declared"},
          {"ixway/local", "Ixway.Gateway.Routing.Declared"},
          {"ixway/staged", "Ixway.Gateway.Routing.Stage"}
        ] do
      profile = %{
        "name" => name,
        "capability" => "standard",
        "targets" => [%{"backend" => "policy-local", "model" => "fast"}],
        "strategy" => %{"module" => module, "opts" => %{}}
      }

      assert {:ok, _} = Connections.put_profile(%{"original" => nil, "profile" => profile}, nil)
    end

    {:ok, root} = Org.create_unit(%{name: "Acme", default_intent: "ixway/org"})

    {:ok, platform} =
      Org.create_unit(%{
        name: "Platform",
        parent_id: root.id,
        default_intent: "ixway/local",
        default_intent_override: true
      })

    {:ok, research} =
      Org.create_unit(%{name: "Research", parent_id: root.id, default_intent: "ixway/gone"})

    {:ok, key, _token} = Admin.create_key(%{name: "ci-runner", default_intent: "ixway/org"})

    {:ok, _membership} =
      Org.create_membership(%{principal_id: key_principal!(key.id).id, org_unit_id: platform.id})

    {:ok, other, _token} = Admin.create_key(%{name: "researcher"})

    {:ok, _membership} =
      Org.create_membership(%{
        principal_id: key_principal!(other.id).id,
        org_unit_id: research.id
      })

    %{root: root, platform: platform, research: research, key: key, other: other}
  end

  describe "the policy list" do
    test "lists one collapsed entry per policy, with its counts and badges", ctx do
      {:ok, plain, _token} = Admin.create_key(%{name: "plain"})
      {:ok, view, html} = live(ctx.conn, @path)

      local = "#" <> Tab.policy_dom_id("ixway/local")
      gone = "#" <> Tab.policy_dom_id("ixway/gone")
      staged = "#" <> Tab.policy_dom_id("ixway/staged")
      none = "#" <> Tab.policy_dom_id(nil)

      # Collapsed by default: nothing is rendered open.
      refute html =~ ~r/<details id="policy-[^"]*"[^>]*\sopen/

      assert has_element?(view, "#routing-policy-list-title", "Policies")
      assert has_element?(view, "#{local} summary", "Enforced")
      assert has_element?(view, "#{local}-counts", "Set On 1")
      assert has_element?(view, "#{local}-counts", "1 Project")
      assert has_element?(view, "#{local}-counts", "1 Key")
      refute has_element?(view, "#routing-policy-list", "locked")

      # A default naming no profile is its own policy, marked as an error.
      assert has_element?(view, "#{gone} summary", "Missing Profile")
      assert has_element?(view, "#{gone}-key-table", "researcher")

      # A profile no level sets and no key gets says so.
      assert has_element?(view, "#{staged} summary", "Not Set")

      # Keys no level reaches get the client's own model.
      assert has_element?(view, "#{none} summary", "No Default")
      assert has_element?(view, "#{none}-key-table-row-#{plain.id}", "plain")
    end

    test "Active hides the policies no level sets and no key gets", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      staged = "#" <> Tab.policy_dom_id("ixway/staged")
      local = "#" <> Tab.policy_dom_id("ixway/local")

      assert has_element?(view, staged)
      refute has_element?(view, "#routing-policy-hidden")

      view |> element("#routing-policy-show") |> render_change(%{"show" => "active"})

      refute has_element?(view, staged)
      assert has_element?(view, local)
      assert has_element?(view, "#routing-policy-hidden", "of")

      view |> element("#routing-policy-show") |> render_change(%{"show" => "all"})

      assert has_element?(view, staged)
      refute has_element?(view, "#routing-policy-hidden")
    end

    test "an entry shows its inheritance tree, from the level that sets it up", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      local = "#" <> Tab.policy_dom_id("ixway/local")
      org = "#" <> Tab.policy_dom_id("ixway/org")

      # The team that sets it, enforced, under the organization above it.
      assert has_element?(view, "#{local}-row-team-#{ctx.platform.id}", "Platform")
      assert has_element?(view, "#{local}-row-team-#{ctx.platform.id}", "Enforced")
      assert has_element?(view, "#{local}-row-team-#{ctx.platform.id}", "1 Key")
      assert has_element?(view, "#{local}-row-organization-#{ctx.root.id}", "Acme")
      refute has_element?(view, "#{local}-row-organization-#{ctx.root.id}", "Enforced")

      # The key's own default loses to the enforced team: it is counted as
      # overridden on its own policy and struck through on the one it gets.
      assert has_element?(view, "#{org}-impact", "(1 Overridden)")
      assert has_element?(view, "#{local}-key-table-#{ctx.key.id}-from", "Unit · Platform")

      assert has_element?(
               view,
               "#{local}-key-table-#{ctx.key.id}-from .line-through",
               "ixway/org"
             )
    end

    test "the descent and its rules sit behind (i), not in sentences on the page", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      # The levels by the names the policy rows give them.
      assert has_element?(
               view,
               "#routing-policy-about",
               "Organization → Project → Unit → Person → Key"
             )

      assert has_element?(view, "#routing-policy-about", "Enforced")
      assert has_element?(view, "#routing-policy-about", "names a profile itself")
      assert has_element?(view, ~s(#routing-policy-doc[href="/docs/routing-policy#descent"]))

      refute has_element?(view, "#routing-policy-how")
      refute has_element?(view, "#routing-policy-overrides")
      refute has_element?(view, "#routing-readiness")
      refute has_element?(view, "#settings-group-routing")
    end
  end

  test "selecting a key explains it with the same answer the projection installs", ctx do
    {:ok, view, _html} = live(ctx.conn, @path)

    local = "#" <> Tab.policy_dom_id("ixway/local")
    refute has_element?(view, "#{local}-key-table-row-#{ctx.key.id}[aria-current]")
    view |> element("#{local}-key-table-row-#{ctx.key.id} a") |> render_click()

    # The selected key's row is current: marked for assistive technology,
    # and every cell carries the class the row's wash reads.
    assert has_element?(
             view,
             "#{local}-key-table-row-#{ctx.key.id}.ix-row-current[aria-current=true]"
           )

    assert has_element?(
             view,
             "#{local}-key-table .ix-row-current #{local}-key-table-#{ctx.key.id}-from"
           )

    assert has_element?(view, "#routing-policy-why h2", "Key Route")
    assert has_element?(view, "#routing-policy-why-result", "ixway/local")
    assert has_element?(view, "#routing-policy-why-steps", "enforced default")
    refute has_element?(view, "#routing-policy-why-steps", "locked")
    assert has_element?(view, "#routing-policy-why-steps", "allowed to use that profile")
    assert has_element?(view, "#routing-policy-credentials", "Edit Key Default")

    assert Projection.warm() == :ok
    assert {:ok, %{intent: "ixway/local"}} = Ixway.Gateway.RoutingPolicy.lookup(ctx.key.id)
  end

  test "Find reaches any level or key by name and opens its editor", ctx do
    {:ok, view, _html} = live(ctx.conn, @path)

    # With nothing typed, the organization and projects are one click away.
    assert has_element?(view, "#routing-policy-find-organization-#{ctx.root.id}", "Acme")

    view |> form("#routing-policy-find-form", find: %{q: "resea"}) |> render_change()

    assert has_element?(view, "#routing-policy-find-team-#{ctx.research.id}", "Research")
    assert has_element?(view, "#routing-policy-find-key-#{ctx.other.id}", "researcher")
    refute has_element?(view, "#routing-policy-find-team-#{ctx.platform.id}")

    view |> element("#routing-policy-find-team-#{ctx.research.id}") |> render_click()

    assert has_element?(view, "#routing-policy-editor", "Unit · Research")
    assert has_element?(view, "#routing-policy-editor", "Enforce below")

    view |> form("#routing-policy-find-form", find: %{q: "nothing-like-this"}) |> render_change()
    assert has_element?(view, "#routing-policy-find-results", "No matches.")
  end

  test "a team's default is staged in the review and saved through the org model", ctx do
    {:ok, view, _html} = live(ctx.conn, @path <> "&select=team:#{ctx.research.id}")

    assert has_element?(view, "#routing-policy-editor", "Enforce below")

    view
    |> form("#routing-policy-default-form",
      default: %{
        kind: "team",
        id: ctx.research.id,
        intent: "ixway/staged",
        locked: "true"
      }
    )
    |> render_change()

    gone = "#" <> Tab.policy_dom_id("ixway/gone")
    staged = "#" <> Tab.policy_dom_id("ixway/staged")

    assert has_element?(view, "#routing-policy-editor .is-changed")
    assert has_element?(view, "#{gone}-row-team-#{ctx.research.id} .is-changed")
    # Staging stores nothing.
    assert Repo.get!(Unit, ctx.research.id).default_intent == "ixway/gone"

    ConfigureReview.save_review(view)

    assert %Unit{default_intent: "ixway/staged", default_intent_override: true} =
             Repo.get!(Unit, ctx.research.id)

    assert has_element?(view, "#{staged}-key-table-row-#{ctx.other.id}", "researcher")
    assert has_element?(view, "#{staged}-row-team-#{ctx.research.id}", "Enforced")
    refute has_element?(view, gone)
  end

  test "a person's default is editable too", ctx do
    {:ok, human} = Org.create_principal(%{kind: "human", display_name: "dana"})
    {:ok, _} = Org.create_membership(%{principal_id: human.id, org_unit_id: ctx.platform.id})

    {:ok, view, _html} = live(ctx.conn, @path <> "&select=person:#{human.id}")

    assert has_element?(view, "#routing-policy-editor", "Person · dana")

    view
    |> form("#routing-policy-default-form",
      default: %{kind: "person", id: human.id, intent: "ixway/org"}
    )
    |> render_change()

    ConfigureReview.save_review(view)
    assert %Principal{default_intent: "ixway/org"} = Repo.get!(Principal, human.id)
  end

  describe "many keys" do
    setup do
      keys =
        for n <- 1..60 do
          name = "bulk-" <> String.pad_leading(Integer.to_string(n), 3, "0")
          {:ok, key, _token} = Admin.create_key(%{name: name, default_intent: "ixway/staged"})
          key
        end

      %{bulk: keys}
    end

    test "render a bounded preview and count the rest", ctx do
      {:ok, view, html} = live(ctx.conn, @path)

      staged = "#" <> Tab.policy_dom_id("ixway/staged")

      assert has_element?(view, "#{staged}-counts", "60 Keys")
      assert has_element?(view, "#{staged}-impact", "60")

      # Five rows of 60, and a link to the rest; no other key is rendered.
      assert view |> element("#{staged}-key-table") |> render() |> count_rows() == 5
      assert has_element?(view, "#{staged}-keys-all", "All 60 Keys")
      assert ~r/bulk-\d{3}/ |> Regex.scan(html) |> Enum.uniq() |> length() == 5
    end

    test "a focused policy pages and filters its keys", ctx do
      staged = "#" <> Tab.policy_dom_id("ixway/staged")
      {:ok, view, _html} = live(ctx.conn, @path)

      view |> element("#{staged}-keys-all") |> render_click()
      assert_patch(view, "/configure/routing?policy=ixway%2Fstaged&tab=policy")

      assert has_element?(view, "details#{staged}[open]")
      assert view |> element("#{staged}-key-table") |> render() |> count_rows() == 25
      assert has_element?(view, "#policy-keys-pager-range", "1–25 of 60")
      refute has_element?(view, "#policy-keys-pager-size option[value=all]")

      view |> element("#policy-keys-pager-last") |> render_click()
      assert has_element?(view, "#policy-keys-pager-range", "51–60 of 60")
      assert has_element?(view, "#{staged}-key-table", "bulk-060")

      view |> form("#policy-keys-filter", keys: %{q: "bulk-04"}) |> render_change()
      assert view |> element("#{staged}-key-table") |> render() |> count_rows() == 10
      refute has_element?(view, "#policy-keys-pager")
      assert has_element?(view, "#{staged}-key-table", "bulk-045")

      # Selecting a key keeps the policy focused and its filter.
      [key | _] = Enum.filter(ctx.bulk, &(&1.name == "bulk-045"))
      view |> element("#{staged}-key-table-row-#{key.id} a") |> render_click()
      assert has_element?(view, "#{staged}-key-table-row-#{key.id}[aria-current=true]")
      assert has_element?(view, "#routing-policy-why", "bulk-045")
      assert has_element?(view, "details#{staged}[open]")
      assert view |> element("#{staged}-key-table") |> render() |> count_rows() == 10

      view |> element("#{staged}-keys-less") |> render_click()
      assert view |> element("#{staged}-key-table") |> render() |> count_rows() == 5
    end

    test "Find caps its results", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      html = view |> form("#routing-policy-find-form", find: %{q: "bulk"}) |> render_change()

      assert length(Regex.scan(~r/id="routing-policy-find-key-/, html)) == 10
      assert has_element?(view, "#routing-policy-find-results", "+50 more")
    end
  end

  # The table's body rows (the header is a row too).
  defp count_rows(html), do: length(Regex.scan(~r/role="row"/, html)) - 1

  test "Advanced holds the gateway-wide overrides, settings and configuration", ctx do
    assert {:ok, _} =
             Settings.put("routing.stage.confidence_threshold", 0.45, nil, "test")

    {:ok, view, _html} = live(ctx.conn, "/configure/routing?tab=advanced")

    assert has_element?(view, "#settings-tab-advanced[aria-current=page]")
    assert has_element?(view, "#routing-policy-overrides", "overrides 1 profile")
    assert has_element?(view, "#routing-policy-overrides", "ixway/staged")
    assert has_element?(view, "#settings-group-routing")
    assert has_element?(view, "#setting-routing-stage-confidence_threshold")
    assert has_element?(view, "#routing-readiness")
    refute has_element?(view, "#routing-policy-tree")
  end

  describe "a forged edit is refused" do
    test "by a role without configure_gateway", ctx do
      reader = Ixway.AccountsFixtures.user_fixture(%{role: "security_admin"})
      conn = log_in_user(build_conn(), reader)

      # A security admin opens Data & privacy but holds no configure_gateway.
      assert {:ok, view, _html} = live(conn, "/configure/data")

      render_hook(view, "policy_default", %{
        "default" => %{"kind" => "team", "id" => ctx.research.id, "intent" => "ixway/org"}
      })

      assert render(view) =~ "Your current permissions cannot perform this action."
      refute has_element?(view, "#review-bar-save")

      assert Repo.get!(Unit, ctx.research.id).default_intent == "ixway/gone"
    end

    test "at commit, for a scope without the authority", ctx do
      {:ok, change} =
        RoutingPolicyChange.build("team", ctx.research.id, "ixway/org", false)

      analyst = Ixway.AccountsFixtures.user_fixture(%{role: "analyst"})

      assert {:error, _reason} = RoutingPolicyChange.commit(Scope.for_user(analyst), change)
      assert Repo.get!(Unit, ctx.research.id).default_intent == "ixway/gone"

      # The same change commits for the owner.
      assert {:ok, _unit} = RoutingPolicyChange.commit(ctx.scope, change)
      assert Repo.get!(Unit, ctx.research.id).default_intent == "ixway/org"
    end

    test "at commit, when the row changed since it was staged", ctx do
      {:ok, change} =
        RoutingPolicyChange.build("team", ctx.research.id, "ixway/org", false)

      {:ok, _unit} = Org.update_unit(ctx.research.id, %{default_intent: "ixway/local"})

      assert {:error, message} = RoutingPolicyChange.commit(ctx.scope, change)
      assert message =~ "changed since you staged it"
    end

    test "at commit, for a profile that does not exist", ctx do
      {:ok, change} =
        RoutingPolicyChange.build("team", ctx.research.id, "ixway/typo", false)

      assert {:error, message} = RoutingPolicyChange.commit(ctx.scope, change)
      assert message =~ "No routing profile"
    end
  end

  defp key_principal!(key_id) do
    identity =
      Repo.one!(
        from i in PrincipalIdentity,
          where: i.kind == "virtual_key" and i.value == ^key_id and is_nil(i.valid_until)
      )

    Repo.get!(Principal, identity.principal_id)
  end
end
