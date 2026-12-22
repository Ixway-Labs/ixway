defmodule IxwayWeb.ConfigureOrgImportTest do
  @moduledoc """
  Settings › Organization › Units › Import…: upload a CSV or JSON roster,
  review the plan, apply it (ADR-0272). A reader who may not change the
  organization sees the button disabled, and a forged apply writes nothing.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Accounts.User
  alias Ixway.Org
  alias Ixway.Org.{Principal, Unit}
  alias Ixway.Repo

  @path "/configure/organization"
  @header "unit_path,unit_kind,person_name,person_kind,email_or_handle,external_ref,full_list\n"

  setup :register_and_log_in_owner

  defp csv(rows), do: @header <> Enum.join(rows, "\n") <> "\n"

  defp open_import(conn) do
    {:ok, view, _html} = live(conn, @path)
    view |> element("#org-import-open") |> render_click()
    view
  end

  defp upload!(view, name, content, type \\ "text/csv") do
    input =
      file_input(view, "#org-import-form", :org_import, [
        %{name: name, content: content, type: type}
      ])

    render_upload(input, name)
    view
  end

  defp preview!(view, params \\ %{}) do
    view |> form("#org-import-form", import: params) |> render_submit()
    view
  end

  defp unit(path), do: Repo.get_by(Unit, path: path)

  test "Import… opens the upload step beside Add unit", %{conn: conn} do
    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "#org-units-panel #org-import-open")
    refute has_element?(view, "#org-import-dialog")

    view |> element("#org-import-open") |> render_click()
    assert has_element?(view, "#org-import-dialog")
    assert has_element?(view, "#org-import-form input[type=file]")
    assert has_element?(view, "#org-import-preview[disabled]")
    assert has_element?(view, ~s(#org-import-guide[href="/docs/organization#importing"]))
    assert has_element?(view, "#org-import-example[download]")
  end

  test "a valid CSV previews its changes as counts and rows, unchanged collapsed", %{conn: conn} do
    {:ok, _} = Org.create_unit(%{name: "Sales", kind: "department"})

    view =
      conn
      |> open_import()
      |> upload!("org.csv", csv(["Engineering/Platform,team,Ada,,,E1,", "Sales,,,,,,"]))

    assert has_element?(view, "#org-import-file", "org.csv")
    refute has_element?(view, "#org-import-preview[disabled]")
    preview!(view)

    assert has_element?(
             view,
             "#org-import-counts",
             "Creates 2 units, 1 person · moves 0 · links 0 accounts · retires 0 · 1 unchanged"
           )

    assert has_element?(view, "#org-import-changes tr", "Add unit")
    assert has_element?(view, "#org-import-changes tr", "Ada")
    refute has_element?(view, "#org-import-changes tr", "No change")

    view |> element("#org-import-show-unchanged", "Show unchanged (1)") |> render_click()
    assert has_element?(view, "#org-import-changes tr", "No change")
    refute has_element?(view, "#org-import-apply[disabled]")
    refute unit("/engineering")
  end

  test "an invalid row is named and keeps Apply disabled", %{conn: conn} do
    view =
      conn
      |> open_import()
      |> upload!("org.csv", csv(["Eng,,Ada,,,E1,", "Eng,,Bob,robot,bob,,"]))
      |> preview!()

    assert has_element?(
             view,
             "#org-import-errors",
             "Row 3: person_kind must be one of human, agent, service"
           )

    assert has_element?(view, "#org-import-apply[disabled]")
  end

  test "Apply import creates the units and people, closes and reloads", %{conn: conn} do
    view =
      conn
      |> open_import()
      |> upload!("org.csv", csv(["Engineering/Platform,team,Ada,,,E1,true"]))
      |> preview!()

    view |> element("#org-import-apply") |> render_click()

    refute has_element?(view, "#org-import-dialog")
    assert render(view) =~ "Imported: 2 units, 1 person, 0 moves"
    assert %Unit{id: id, roster_complete: true} = unit("/engineering/platform")
    assert has_element?(view, "#unit-#{id}")
    assert Repo.get_by!(Principal, external_ref: "E1").display_name == "Ada"
  end

  test "a plan the organization moved past returns to the preview with the new plan",
       %{conn: conn} do
    view =
      conn
      |> open_import()
      |> upload!("org.csv", csv(["Eng,,Ada,,,E1,"]))
      |> preview!()

    assert has_element?(view, "#org-import-counts", "Creates 1 unit, 1 person")
    {:ok, _} = Org.create_unit(%{name: "Eng"})

    view |> element("#org-import-apply") |> render_click()

    assert has_element?(
             view,
             "#org-import-notice",
             "The organization changed since this preview; review the new plan"
           )

    assert has_element?(view, "#org-import-counts", "Creates 0 units, 1 person")
    refute Repo.get_by(Principal, external_ref: "E1")

    view |> element("#org-import-apply") |> render_click()
    refute has_element?(view, "#org-import-dialog")
    assert Repo.get_by(Principal, external_ref: "E1")
  end

  test "a JSON roster previews and applies", %{conn: conn} do
    json =
      Jason.encode!(%{
        "format" => "ixway.organization",
        "version" => 1,
        "units" => [%{"path" => "Sales", "kind" => "department"}],
        "people" => [%{"name" => "Grace", "unit" => "Sales/EMEA", "external_ref" => "G1"}]
      })

    view =
      conn
      |> open_import()
      |> upload!("org.json", json, "application/json")
      |> preview!()

    assert has_element?(view, "#org-import-counts", "Creates 2 units, 1 person")
    view |> element("#org-import-apply") |> render_click()
    assert %Unit{kind: "department"} = unit("/sales")
    assert Repo.get_by!(Principal, external_ref: "G1").display_name == "Grace"
  end

  test "a future effective date is refused before planning", %{conn: conn} do
    view =
      conn
      |> open_import()
      |> upload!("org.csv", csv(["Eng,,Ada,,,E1,"]))
      |> preview!(%{"effective_date" => Date.to_iso8601(Date.add(Date.utc_today(), 2))})

    assert has_element?(view, "#org-import-dialog", "The effective date is in the future.")
    refute has_element?(view, "#org-import-counts")
  end

  describe "a reader who may not change the organization" do
    test "sees Import… disabled", %{conn: _conn} do
      owner = Ixway.AccountsFixtures.user_fixture(%{role: "owner"})

      conn =
        log_in_user(build_conn(), owner, token_method: "magic_link")

      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#org-import-open[disabled]")
    end

    test "a forged apply after losing the role writes nothing", %{conn: conn, user: user} do
      view =
        conn
        |> open_import()
        |> upload!("org.csv", csv(["Eng,,Ada,,,E1,"]))
        |> preview!()

      user |> Ecto.Changeset.change(role: "finance") |> Repo.update!()
      _ = Repo.get!(User, user.id)

      render_click(view, "org_import_apply", %{})
      refute unit("/eng")
      refute Repo.get_by(Principal, external_ref: "E1")
    end
  end
end
