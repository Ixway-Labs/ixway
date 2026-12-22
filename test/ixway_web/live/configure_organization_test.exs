defmodule IxwayWeb.ConfigureOrganizationTest do
  @moduledoc """
  Settings › Organization: the Units tree with its figures and Edit unit
  dialog, People with its filters and Edit person dialog (unit, sign-in
  account, linked identities), and Unassigned activity with its assign flow.
  Every write is refused for a reader who may not change the organization,
  including a forged event.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Access
  alias Ixway.AccountsFixtures
  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Org
  alias Ixway.Pricing.Table

  @model "org-configure-priced-model"
  @path "/configure/organization"

  setup :register_and_log_in_owner

  setup do
    on_exit(fn -> Observe.sync() end)

    {:ok, _} =
      Table.put_rows(
        for usage <- ~w(input output) do
          %{
            pattern: @model,
            usage_type: usage,
            usd_per_million: Decimal.new(10),
            effective_from: ~U[2026-01-01 00:00:00Z],
            provenance: "catalog"
          }
        end
      )

    {:ok, key, _} =
      Keys.create_key(%{name: "org-configure-#{System.unique_integer([:positive])}"})

    {:ok, eng} = Org.create_unit(%{name: "Engineering", kind: "department"})
    {:ok, platform} = Org.create_unit(%{name: "Platform", kind: "team", parent_id: eng.id})
    {:ok, infra} = Org.create_unit(%{name: "Infra", kind: "team", parent_id: platform.id})
    %{key: key, eng: eng, platform: platform, infra: infra}
  end

  describe "units" do
    test "a unit's chevron hides and shows its sub-units in place", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      # A small tree opens whole.
      assert has_element?(view, "#unit-#{ctx.infra.id}")
      assert has_element?(view, "#unit-#{ctx.eng.id}-toggle[aria-expanded=true]")
      refute has_element?(view, "#unit-#{ctx.infra.id}-toggle")

      view |> element("#unit-#{ctx.eng.id}-toggle") |> render_click()
      assert has_element?(view, "#unit-#{ctx.eng.id}")
      refute has_element?(view, "#unit-#{ctx.platform.id}")
      refute has_element?(view, "#unit-#{ctx.infra.id}")
      assert has_element?(view, "#unit-#{ctx.eng.id}-toggle[aria-expanded=false]")

      view |> element("#unit-#{ctx.eng.id}-toggle") |> render_click()
      assert has_element?(view, "#unit-#{ctx.platform.id}")
      assert has_element?(view, "#unit-#{ctx.infra.id}")
    end

    test "rows show members, rolled-up spend and requests, and adoption in words", ctx do
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Ada"})
      {:ok, idle} = Org.create_principal(%{kind: "human", display_name: "Not Yet"})
      {:ok, _} = Org.create_membership(%{principal_id: idle.id, org_unit_id: ctx.platform.id})
      {:ok, _} = Org.update_unit(ctx.platform.id, %{roster_complete: true})
      # Spend is placed by the unit in force at its hour, so the placement
      # starts before this hour's bucket.
      {:ok, _} =
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: ctx.platform.id,
          valid_from: DateTime.add(DateTime.utc_now(), -2, :hour)
        })

      {:ok, _} =
        Org.claim_identity(%{principal_id: person.id, kind: "asserted_user", value: "ada-u"})

      settle!(ctx.key, asserted_user: "ada-u", tokens: 5000)
      Observe.sync()

      {:ok, view, _html} = live(ctx.conn, @path)

      assert has_element?(view, "#unit-#{ctx.platform.id}-members", "2")
      assert has_element?(view, "#unit-#{ctx.eng.id}-members", "2 incl. sub-units")
      assert has_element?(view, "#unit-#{ctx.platform.id}-requests", "1")
      # Engineering's figures include Platform's.
      assert has_element?(view, "#unit-#{ctx.eng.id}-requests", "1")
      assert has_element?(view, "#unit-#{ctx.eng.id}-spend", "$")
      assert has_element?(view, "#unit-#{ctx.infra.id}-spend", "—")
      # Each priced unit carries its share of the organization's spend, as a
      # bar that says the share in words. All of it was Platform's here.
      assert has_element?(
               view,
               ~s(#unit-#{ctx.platform.id}-share [role=meter][aria-label$="100.0% of spend"])
             )

      assert has_element?(view, "#unit-#{ctx.platform.id}-share", "100.0% of spend")
      assert has_element?(view, ~s(#unit-#{ctx.platform.id}-spend [title^="100.0% of spend"]))
      refute has_element?(view, "#unit-#{ctx.infra.id}-share")
      # Adoption: the people active in the window, of the people listed;
      # Off while not turned on; — with no one listed.
      assert has_element?(view, "#org-units th", "Adoption")
      assert has_element?(view, "#unit-#{ctx.platform.id}-adoption", "1 of 2")
      assert has_element?(view, "#unit-#{ctx.eng.id}-adoption", "Off")
      refute has_element?(view, "#unit-#{ctx.eng.id}-adoption", " of ")
      assert has_element?(view, "#unit-#{ctx.infra.id}-adoption", "—")
      assert has_element?(view, "#unit-#{ctx.eng.id} td", "Department")
    end

    test "Add unit opens a dialog that adds a unit under the chosen parent", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)
      refute has_element?(view, "#org-unit-dialog")

      view |> element("#org-unit-add") |> render_click()
      assert has_element?(view, "#org-unit-dialog")

      # Whether a unit's list is complete is not asked while adding it.
      refute has_element?(view, ~s(#unit-form [name="unit[roster_complete]"]))
      refute has_element?(view, "#unit-form", "adoption")

      view
      |> form("#unit-form", unit: %{name: "Data", kind: "team", parent_id: ctx.eng.id})
      |> render_submit()

      refute has_element?(view, "#org-unit-dialog")
      assert {:ok, data} = find_unit("Data")
      assert data.parent_id == ctx.eng.id
      assert has_element?(view, "#unit-#{data.id}", "Data")
    end

    test "Add sub-unit… presets the parent", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)
      view |> element("#unit-#{ctx.infra.id}-menu-add-sub") |> render_click()
      assert has_element?(view, ~s(#unit-parent option[value="#{ctx.infra.id}"][selected]))
    end

    test "a row opens Edit unit, which renames and moves, and asks nothing about adoption", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      view |> element("#unit-#{ctx.platform.id}-edit") |> render_click()
      assert has_element?(view, "#org-unit-dialog", "Edit Platform")
      assert has_element?(view, ~s(#unit-name[value="Platform"]))
      # Its own sub-unit is not offered as a parent.
      refute has_element?(view, ~s(#unit-parent input[value="#{ctx.infra.id}"]))

      view
      |> form("#unit-form",
        unit: %{name: "Platform Eng", kind: "team", parent_id: ""}
      )
      |> render_submit()

      assert {:ok, unit} = Org.get_unit(ctx.platform.id)
      assert unit.name == "Platform Eng"
      assert unit.parent_id == nil
      assert {:ok, %{path: "/platform-eng/infra"}} = Org.get_unit(ctx.infra.id)
      refute has_element?(view, ~s(#unit-form [name="unit[roster_complete]"]))
    end

    test "a parent that would close a cycle is refused in the dialog", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)
      view |> element("#unit-#{ctx.eng.id}-edit") |> render_click()

      # Forged: the picker does not offer a sub-unit.
      view
      |> element("#unit-form")
      |> render_submit(%{
        unit: %{name: "Engineering", kind: "department", parent_id: ctx.infra.id}
      })

      assert has_element?(
               view,
               "#org-unit-dialog [data-editor-error]",
               "Parent cannot be the unit itself"
             )

      assert {:ok, %{parent_id: nil}} = Org.get_unit(ctx.eng.id)
    end

    test "Show AI adoption… confirms the real count, and Hide AI adoption turns it off", ctx do
      for name <- ["Ann", "Ben", "Cal"] do
        {:ok, person} = Org.create_principal(%{kind: "human", display_name: name})
        {:ok, _} = Org.create_membership(%{principal_id: person.id, org_unit_id: ctx.infra.id})
      end

      {:ok, view, _html} = live(ctx.conn, @path)
      refute has_element?(view, "#unit-#{ctx.infra.id}-menu-hide-adoption")

      view |> element("#unit-#{ctx.infra.id}-menu-adoption") |> render_click()

      assert has_element?(
               view,
               "#unit-adoption-count",
               "Infra lists 3 people. Is that everyone in it, including people who don't use AI yet?"
             )

      assert has_element?(view, "#unit-adoption-dialog", "add them under People first")
      assert has_element?(view, "#unit-adoption-dialog", "Not yet")

      view |> element("#unit-adoption-yes") |> render_click()
      refute has_element?(view, "#unit-adoption-dialog")
      assert {:ok, %{roster_complete: true}} = Org.get_unit(ctx.infra.id)
      assert has_element?(view, "#unit-#{ctx.infra.id}-adoption", "0 of 3")

      view |> element("#unit-#{ctx.infra.id}-menu-hide-adoption") |> render_click()
      assert {:ok, %{roster_complete: false}} = Org.get_unit(ctx.infra.id)
      assert has_element?(view, "#unit-#{ctx.infra.id}-adoption", "Off")
    end

    test "Show AI adoption is disabled until the unit lists people", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)

      assert has_element?(
               view,
               "#unit-#{ctx.infra.id}-menu-adoption[disabled]",
               "Show AI adoption (add people first)"
             )
    end

    test "Retire unit and Reactivate unit change its status", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)
      view |> element("#unit-#{ctx.infra.id}-menu-retire") |> render_click()
      assert {:ok, %{status: "retired"}} = Org.get_unit(ctx.infra.id)
      assert has_element?(view, "#unit-#{ctx.infra.id}", "Retired")

      view |> element("#unit-#{ctx.infra.id}-menu-reactivate") |> render_click()
      assert {:ok, %{status: "active"}} = Org.get_unit(ctx.infra.id)
    end

    test "View members opens People filtered to the unit, and Workforce is a named item", ctx do
      {:ok, inside} = Org.create_principal(%{kind: "human", display_name: "Inside"})
      {:ok, _outside} = Org.create_principal(%{kind: "human", display_name: "Outside"})
      {:ok, _} = Org.create_membership(%{principal_id: inside.id, org_unit_id: ctx.infra.id})

      {:ok, view, _html} = live(ctx.conn, @path)

      assert has_element?(
               view,
               ~s(#unit-#{ctx.eng.id}-menu-workforce[href*="/workforce?org_unit=#{ctx.eng.id}"])
             )

      view |> element("#unit-#{ctx.infra.id}-menu-members") |> render_click()
      assert_patch(view, "/configure/organization?tab=people")
      assert has_element?(view, "#principal-#{inside.id}")
      refute has_element?(view, "#org-principals", "Outside")
    end

    test "Move someone and the always-open add forms are gone", ctx do
      {:ok, view, _html} = live(ctx.conn, @path)
      refute has_element?(view, "#membership-form")
      refute has_element?(view, "#unit-form")
      refute has_element?(view, "#org-units-panel", "Move someone")

      {:ok, people, _html} = live(ctx.conn, @path <> "?tab=people")
      refute has_element?(people, "#membership-form")
      refute has_element?(people, "#person-form")
    end
  end

  describe "people" do
    setup ctx do
      {:ok, ada} =
        Org.create_principal(%{
          kind: "human",
          display_name: "Ada",
          external_ref: "ada@example.test"
        })

      {:ok, bot} = Org.create_principal(%{kind: "agent", display_name: "Build bot"})
      {:ok, gone} = Org.create_principal(%{kind: "human", display_name: "Gone Person"})
      {:ok, _} = Org.update_principal(gone.id, %{status: "retired"})
      {:ok, _} = Org.create_membership(%{principal_id: ada.id, org_unit_id: ctx.platform.id})
      %{ada: ada, bot: bot, gone: gone}
    end

    test "rows show the unit as a path, and the filters narrow them", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")

      # The leaf is the useful part, so it is never the part cut: it reads in
      # full, and the path above it is a muted line that loses its start.
      assert has_element?(view, "#principal-#{ctx.ada.id}-unit-leaf", "Platform")

      assert has_element?(
               view,
               ~s(#principal-#{ctx.ada.id}-unit-parent[title="Engineering › Platform"]),
               "Engineering"
             )

      assert has_element?(view, "#principal-#{ctx.bot.id}-unit", "—")
      refute has_element?(view, "#principal-#{ctx.bot.id}-unit-leaf")
      assert has_element?(view, "#principal-#{ctx.ada.id}", "Person")
      refute has_element?(view, "#principal-#{ctx.gone.id}")

      assert has_element?(
               view,
               ~s(#principal-#{ctx.ada.id}-menu-workforce[href*="/workforce?principal=#{ctx.ada.id}"])
             )

      filter(view, %{q: "example.test"})
      assert has_element?(view, "#principal-#{ctx.ada.id}")
      refute has_element?(view, "#principal-#{ctx.bot.id}")

      filter(view, %{kind: "agent"})
      assert has_element?(view, "#principal-#{ctx.bot.id}")
      refute has_element?(view, "#principal-#{ctx.ada.id}")

      filter(view, %{unit: ctx.platform.id})
      assert has_element?(view, "#principal-#{ctx.ada.id}")
      refute has_element?(view, "#principal-#{ctx.bot.id}")

      filter(view, %{retired: "true"})
      assert has_element?(view, "#principal-#{ctx.gone.id}-status", "Retired")
    end

    test "the table sorts by name, unit and spend", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      assert has_element?(view, ~s(#org-principals th[aria-sort=ascending]), "Name")
      assert names(view) |> Enum.filter(&(&1 in ["Ada", "Build bot"])) == ["Ada", "Build bot"]

      view |> element("#sort-org-principals-name") |> render_click()
      assert has_element?(view, ~s(#org-principals th[aria-sort=descending]), "Name")
      assert names(view) |> Enum.filter(&(&1 in ["Ada", "Build bot"])) == ["Build bot", "Ada"]

      # A person with no unit sorts after everyone placed.
      view |> element("#sort-org-principals-unit") |> render_click()
      assert has_element?(view, ~s(#org-principals th[aria-sort=ascending]), "Unit")
      assert hd(names(view)) == "Ada"

      view |> element("#sort-org-principals-spend") |> render_click()
      assert has_element?(view, ~s(#org-principals th[aria-sort=descending]), "Spend")
    end

    test "Add person opens a dialog that adds and places someone", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#org-person-add") |> render_click()

      view
      |> form("#person-form",
        person: %{
          display_name: "Grace",
          kind: "human",
          external_ref: "",
          org_unit_id: ctx.infra.id
        }
      )
      |> render_submit()

      refute has_element?(view, "#org-person-dialog")
      assert [%{principal: grace, unit: unit}] = roster_named("Grace")
      assert unit.id == ctx.infra.id
      assert has_element?(view, "#principal-#{grace.id}-unit-leaf", "Infra")
      assert has_element?(view, "#principal-#{grace.id}-unit-parent", "Engineering › Platform")
    end

    test "Edit person saves details and moves them from today", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.ada.id}-edit") |> render_click()
      assert has_element?(view, "#org-person-dialog", "Edit Ada")

      view
      |> form("#person-form", person: %{org_unit_id: ctx.infra.id})
      |> render_change()

      assert has_element?(
               view,
               "#person-unit-move",
               "Moves them from Engineering › Platform to Engineering › Platform › Infra from today; history stays with Engineering › Platform."
             )

      view
      |> form("#person-form", person: %{display_name: "Ada L", org_unit_id: ctx.infra.id})
      |> render_submit()

      assert {:ok, %{display_name: "Ada L"}} = Org.get_principal(ctx.ada.id)
      [current, closed] = Org.list_memberships(ctx.ada.id)
      assert current.org_unit_id == ctx.infra.id and is_nil(current.valid_until)
      assert closed.org_unit_id == ctx.platform.id and closed.valid_until
    end

    test "Edit person saves in its actions, and what is linked acts at once below them", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.ada.id}-edit") |> render_click()

      # The person's own fields and their Save, in the dialog's actions area.
      assert has_element?(view, "#person-form #person-name")
      assert has_element?(view, "#person-form #person-unit")
      assert has_element?(view, "#person-form [data-editor-actions] #person-save", "Save")

      # The account and identities sit apart, outside the form Save submits,
      # under a note that they apply at once.
      assert has_element?(view, "#person-linked", "Linked Accounts")
      assert has_element?(view, "#person-linked-note", "Changes here apply immediately")
      assert has_element?(view, "#person-linked #person-account-section")
      assert has_element?(view, "#person-linked #person-identities")
      refute has_element?(view, "#person-form #person-account-section")
      refute has_element?(view, "#person-form #person-identities")
    end

    test "Add person has no linked area until the person exists", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#org-person-add") |> render_click()

      assert has_element?(view, "#person-form [data-editor-actions] #person-save", "Add person")
      refute has_element?(view, "#person-linked")
    end

    test "Change unit… opens the dialog on the unit alone", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.bot.id}-menu-unit") |> render_click()

      assert has_element?(view, "#org-person-dialog", "Change Unit for Build bot")
      refute has_element?(view, "#person-name")

      view |> form("#person-form", person: %{org_unit_id: ctx.eng.id}) |> render_submit()
      assert [%{unit: %{id: unit_id}}] = roster_named("Build bot")
      assert unit_id == ctx.eng.id
    end

    test "a person links to a sign-in account and unlinks from it", ctx do
      account = AccountsFixtures.user_fixture(%{email: "ada-signin@example.test"})
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.ada.id}-edit") |> render_click()

      view
      |> form("#person-account-form", account: %{user_id: account.id})
      |> render_submit()

      assert {:ok, %{user_id: user_id}} = Org.get_principal(ctx.ada.id)
      assert user_id == account.id
      assert has_element?(view, "#person-account-email", "ada-signin@example.test")
      assert has_element?(view, "#principal-#{ctx.ada.id}-account", "ada-signin@example.test")

      view |> element("#person-account-unlink") |> render_click()
      assert {:ok, %{user_id: nil}} = Org.get_principal(ctx.ada.id)
      assert has_element?(view, "#person-account-form")
    end

    test "an agent cannot be linked to an account", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.bot.id}-edit") |> render_click()
      assert has_element?(view, "#person-account-section", "Only a person can be linked")
      refute has_element?(view, "#person-account-form")
    end

    test "linked identities are listed in words, linked and unlinked", ctx do
      {:ok, identity} =
        Org.claim_identity(%{principal_id: ctx.ada.id, kind: "account_uuid", value: "acct-ada"})

      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.ada.id}-edit") |> render_click()

      assert has_element?(view, "#identity-#{identity.id}", "Claude account")
      assert has_element?(view, "#identity-#{identity.id}", "acct-ada")
      assert has_element?(view, "#identity-#{identity.id}", "Added manually")

      view |> element("#identity-#{identity.id}-unlink") |> render_click()
      refute has_element?(view, "#identity-#{identity.id}")
      assert Org.resolve(%{account_uuid: "acct-ada"}, Org.mapping()) == :unattributed

      view |> element("#person-identity-add") |> render_click()

      view
      |> form("#identity-form", identity: %{kind: "asserted_user", value: "ada-cli"})
      |> render_submit()

      assert Org.resolve(%{asserted_user: "ada-cli"}, Org.mapping()) == {:principal, ctx.ada.id}
      assert has_element?(view, "#person-identities", "Client user id")
    end

    test "Retire and Reactivate change a person's status", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=people")
      view |> element("#principal-#{ctx.bot.id}-menu-retire") |> render_click()
      assert {:ok, %{status: "retired"}} = Org.get_principal(ctx.bot.id)

      filter(view, %{retired: "true"})
      view |> element("#principal-#{ctx.bot.id}-menu-reactivate") |> render_click()
      assert {:ok, %{status: "active"}} = Org.get_principal(ctx.bot.id)
    end
  end

  describe "unassigned activity" do
    test "lists unlinked identities by spend and assigns one to a person", ctx do
      settle!(ctx.key, asserted_user: "orphan-user", tokens: 5000)
      Observe.sync()
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Owner Of Orphan"})

      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=unassigned")

      assert has_element?(
               view,
               "#org-unassigned-intro",
               "Activity from identities that aren't linked to anyone."
             )

      assert has_element?(view, "#org-unassigned tr", "Client user id")
      assert has_element?(view, "#org-unassigned tr", "orphan-user")

      view |> element("#org-unassigned [id$=-menu-assign]") |> render_click()
      assert has_element?(view, "#org-assign-dialog", "orphan-user")

      view |> form("#assign-form", assign: %{principal_id: person.id}) |> render_submit()

      assert Org.resolve(%{asserted_user: "orphan-user"}, Org.mapping()) ==
               {:principal, person.id}

      assert has_element?(view, "#org-unassigned-empty", "All activity is attributed")
    end

    test "an identity can be assigned to a new person named in the dialog", ctx do
      settle!(ctx.key, account_uuid: "acct-new", tokens: 100)
      Observe.sync()

      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=unassigned")
      view |> element("#org-unassigned [id$=-menu-assign]") |> render_click()
      view |> form("#assign-form", assign: %{new_name: "Newcomer"}) |> render_submit()

      assert [%{principal: newcomer}] = roster_named("Newcomer")
      assert newcomer.kind == "human"
      assert Org.resolve(%{account_uuid: "acct-new"}, Org.mapping()) == {:principal, newcomer.id}
    end

    test "the old Identity claims address opens Unassigned activity", ctx do
      {:ok, view, _html} = live(ctx.conn, @path <> "?tab=claims")
      assert has_element?(view, "#org-unassigned-panel")
      assert has_element?(view, "#settings-tab-unassigned[aria-current=page]")
    end
  end

  describe "a reader who may not change the organization" do
    test "a lapsed sign-in sees the tables, opens a dialog read-only, and forged writes are refused",
         ctx do
      owner = AccountsFixtures.user_fixture(%{role: "owner"})

      conn =
        log_in_user(build_conn(), owner, token_method: "magic_link")

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#unit-#{ctx.eng.id}")
      assert has_element?(view, "#org-unit-add[disabled]")

      view |> element("#unit-#{ctx.eng.id}-edit") |> render_click()
      assert has_element?(view, "#unit-form fieldset[disabled]")

      render_click(view, "org_retire_unit", %{"id" => ctx.eng.id})
      render_submit(view, "org_save_unit", %{"unit" => %{"name" => "Forged"}})
      assert {:ok, %{status: "active", name: "Engineering"}} = Org.get_unit(ctx.eng.id)

      # Adoption's confirm opens read-only; its yes and the hide are refused.
      render_click(view, "org_adoption_open", %{"id" => ctx.eng.id})
      assert has_element?(view, "#unit-adoption-yes[disabled]")
      render_click(view, "org_show_adoption", %{})
      assert {:ok, %{roster_complete: false}} = Org.get_unit(ctx.eng.id)

      {:ok, _} = Org.update_unit(ctx.platform.id, %{roster_complete: true})
      render_click(view, "org_hide_adoption", %{"id" => ctx.platform.id})
      assert {:ok, %{roster_complete: true}} = Org.get_unit(ctx.platform.id)
    end

    test "a forged org event from another area is refused by the Org write itself", ctx do
      settle!(ctx.key, asserted_user: "forged-target", tokens: 100)
      Observe.sync()
      {:ok, person} = Org.create_principal(%{kind: "human", display_name: "Target"})
      finance = AccountsFixtures.user_fixture(%{role: "finance"})
      conn = log_in_user(build_conn(), finance)

      # Finance may change Pricing, and nothing in the organization.
      {:ok, view, _html} = live(conn, "/configure/pricing")
      render_click(view, "org_retire_unit", %{"id" => ctx.eng.id})
      assert {:ok, %{status: "active"}} = Org.get_unit(ctx.eng.id)

      render_click(view, "org_adoption_open", %{"id" => ctx.eng.id})
      render_click(view, "org_show_adoption", %{})
      assert {:ok, %{roster_complete: false}} = Org.get_unit(ctx.eng.id)

      render_click(view, "org_assign_open", %{
        "kind" => "asserted_user",
        "value" => "forged-target"
      })

      render_submit(view, "org_assign_identity", %{"assign" => %{"principal_id" => person.id}})
      assert Org.resolve(%{asserted_user: "forged-target"}, Org.mapping()) == :unattributed

      scope = Access.scope(finance)
      assert {:error, :forbidden} = Org.link_account(scope, person.id, finance.id)
      assert {:error, :forbidden} = Org.unlink_account(scope, person.id)
      assert {:error, :forbidden} = Org.update_unit(scope, ctx.eng.id, %{parent_id: nil})
    end
  end

  # Each call states the whole filter row; what it leaves out is the default.
  defp filter(view, params) do
    view
    |> element("#org-people-filters")
    |> render_change(%{filter: Map.merge(%{q: "", unit: "", kind: "", retired: "false"}, params)})
  end

  defp names(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#org-principals [id$=-edit]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp find_unit(name) do
    case Enum.find(Org.list_units(), &(&1.name == name)) do
      nil -> :error
      unit -> {:ok, unit}
    end
  end

  defp roster_named(name), do: Enum.filter(Org.roster(), &(&1.principal.display_name == name))

  defp settle!(key, opts) do
    at = Keyword.get(opts, :at, DateTime.utc_now())

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session:
        Map.merge(
          %{
            id: "org-configure-#{System.unique_integer([:positive])}",
            agent_id: nil,
            parent: nil,
            source: "client_header",
            assertions: %{}
          },
          Map.new(Keyword.take(opts, [:account_uuid, :asserted_user]))
        ),
      request_body: ~s({"model":"x","messages":[]}),
      egress_path: :passthrough,
      requested_model: @model,
      resolved_model: @model,
      key: key,
      usage_override: %{"input_tokens" => Keyword.fetch!(opts, :tokens), "output_tokens" => 1}
    })
  end
end
