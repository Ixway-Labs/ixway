defmodule IxwayWeb.AggregateDimensionDisclosureTest do
  @moduledoc """
  An org-wide aggregate reader without `people_read` (or `content_read`) is
  not offered person or repository dimensions on any aggregate page, and a
  URL naming one is refused rather than applied. A reader who holds the
  disclosure sees exactly what they saw before.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias IxwayWeb.{AccessPolicy, Filters}

  setup :register_and_log_in_user

  @pages ~w(/organization /spend /waste /savings /agents/mcp-servers /agents/network /agents/composition /agents/skills /agents/bill-of-materials)

  defp finance(attrs) do
    Ixway.AccountsFixtures.user_fixture(
      Map.merge(
        %{role: "finance", people_read: false, content_read: false, export_content: false},
        attrs
      )
    )
  end

  defp owner_fixture, do: Ixway.AccountsFixtures.user_fixture(%{role: "owner"})

  defp ignored?(html, param), do: html =~ ~s(id="filter-ignored-#{param}")

  describe "reader_dims/3" do
    test "drops people dims without people_read and repository without content_read" do
      dims = [:window, :key, :user, :principal, :org_unit, :work_repository]

      assert Filters.reader_dims(dims, true, true) == dims
      assert Filters.reader_dims(dims, true, false) == dims -- [:work_repository]
      assert Filters.reader_dims(dims, false, true) == dims -- [:user, :principal]
      assert Filters.reader_dims(dims, false, false) == [:window, :key, :org_unit]
    end

    test "dimension_disclosure/1 follows the caller's grants" do
      assert {false, false} == AccessPolicy.dimension_disclosure(nil)
      assert {false, false} == AccessPolicy.dimension_disclosure(Ixway.Access.scope(finance(%{})))

      assert {true, true} ==
               AccessPolicy.dimension_disclosure(Ixway.Access.scope(owner_fixture()))

      assert {true, false} ==
               AccessPolicy.dimension_disclosure(
                 Ixway.Access.scope(finance(%{people_read: true}))
               )
    end
  end

  describe "chip labels" do
    setup do
      {:ok, principal} =
        Ixway.Org.create_principal(%{kind: "human", display_name: "Chip Label Person"})

      %{principal: principal, location: "/spend?principal=#{principal.id}"}
    end

    defp chip_labels(context), do: Enum.map(context.filters, & &1.label)

    test "Ask context names a person only to a reader with people_read", ctx do
      owner = Ixway.Access.scope(owner_fixture())
      reader = Ixway.Access.scope(finance(%{}))

      assert Enum.any?(
               chip_labels(IxwayWeb.AskContext.derive(ctx.location, owner)),
               &(&1 =~ "Chip Label Person")
             )

      for scope <- [reader, nil] do
        labels = chip_labels(IxwayWeb.AskContext.derive(ctx.location, scope))
        assert labels != []
        refute Enum.any?(labels, &(&1 =~ "Chip Label Person"))
      end
    end

    test "saved view chips name a person only to a reader with people_read", ctx do
      page = IxwayWeb.SavedViews.pages() |> Enum.find(&(&1.path == "/spend"))
      params = %{"principal" => ctx.principal.id}
      owner = Ixway.Access.scope(owner_fixture())
      reader = Ixway.Access.scope(finance(%{}))

      assert Enum.any?(
               IxwayWeb.SavedViews.chips(page, params, owner),
               &(&1 =~ "Chip Label Person")
             )

      refute Enum.any?(
               IxwayWeb.SavedViews.chips(page, params, reader),
               &(&1 =~ "Chip Label Person")
             )
    end
  end

  for page <- @pages do
    @page page

    test "#{page}: a finance reader without people or content has the dimensions refused", %{
      conn: conn
    } do
      conn = log_in_user(conn, finance(%{}))
      id = Ecto.UUID.generate()

      {:ok, view, html} =
        live(conn, @page <> "?" <> URI.encode_query(%{"principal" => id}))

      html = render_async(view) <> html
      assert ignored?(html, "principal")
      refute html =~ ~s(name="principal[]")
    end

    test "#{page}: an owner may still filter by person", %{conn: conn} do
      {:ok, principal} =
        Ixway.Org.create_principal(%{kind: "human", display_name: "Disclosure Person"})

      {:ok, view, html} =
        live(conn, @page <> "?" <> URI.encode_query(%{"principal" => principal.id}))

      html = render_async(view) <> html
      refute ignored?(html, "principal")
    end
  end

  test "cache: repository needs content_read; an owner keeps it", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/cache?work_repository=acme%2Fapp")
    refute ignored?(render_async(view) <> html, "work_repository")

    reader = finance(%{people_read: true})

    {:ok, view, html} =
      live(log_in_user(conn, reader), ~p"/cache?work_repository=acme%2Fapp")

    html = render_async(view) <> html
    assert ignored?(html, "work_repository")
    refute html =~ ~s(name="work_repository[]")
  end

  test "spend: repository needs content_read, people_read alone does not give it", %{conn: conn} do
    people = finance(%{people_read: true})

    {:ok, view, html} =
      live(log_in_user(conn, people), ~p"/spend?work_repository=acme%2Fapp")

    html = render(view) <> html
    assert ignored?(html, "work_repository")
    refute html =~ "Spend by repository"
  end

  test "spend: an owner keeps the repository breakdown", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend")
    assert render(view) =~ "Spend by repository"
  end
end
