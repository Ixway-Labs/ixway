defmodule IxwayWeb.GatewayPeopleDimensionDisclosureTest do
  @moduledoc """
  The repository is work context. A reader who may open a gateway or people
  page but holds no `content_read` (the stock "Platform operator" preset) is
  neither offered the repository dimension nor filtered by it when a URL names
  it, as on the aggregate pages. A reader with `content_read` sees what they
  always saw, and the person dimensions are unchanged for both.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.AccountsFixtures

  setup :register_and_log_in_user

  # {path, the page's own spelling of the repository param}
  @pages [
    {"/routing", "work_repository"},
    {"/requests", "work_repository"},
    {"/workforce", "work_repository"},
    {"/inference-debt", "work_repository"},
    {"/insights", "work_repository"},
    {"/outputs", "work_repository"},
    {"/outputs", "repository"},
    {"/sessions", "work_repository"}
  ]

  # The stock Platform operator: people_read on, content_read off.
  defp platform_operator,
    do:
      AccountsFixtures.user_fixture(%{
        role: "operator",
        people_read: true,
        content_read: false,
        export_content: false
      })

  defp ignored?(html, param), do: html =~ ~s(id="filter-ignored-#{param}")

  defp open(conn, path, params) do
    {:ok, view, html} = live(conn, path <> "?" <> URI.encode_query(params))
    render_async(view) <> render(view) <> html
  end

  for {path, param} <- @pages do
    @path path
    @param param

    test "#{path}: #{param} needs content_read; people_read alone does not give it", %{
      conn: conn
    } do
      html = open(log_in_user(conn, platform_operator()), @path, %{@param => "acme/app"})

      assert ignored?(html, @param)
      refute html =~ ~s(name="#{@param}")
    end

    test "#{path}: #{param} is still honoured for a reader with content_read", %{conn: conn} do
      html = open(conn, @path, %{@param => "acme/app"})

      refute ignored?(html, @param)
    end

    test "#{path}: #{param}: person dimensions are unchanged without content_read", %{
      conn: conn
    } do
      html =
        open(log_in_user(conn, platform_operator()), @path, %{
          "principal" => Ecto.UUID.generate()
        })

      refute ignored?(html, "principal")
    end
  end

  test "outputs: the repository split and grouping need content_read", %{conn: conn} do
    html = open(log_in_user(conn, platform_operator()), "/outputs", %{})
    refute html =~ "By repository"
    refute html =~ "Outputs by repository"
    refute html =~ ~s(id="outputs-group-repository")
    assert html =~ ~s(id="outputs-group-list")

    html = open(conn, "/outputs", %{})
    assert html =~ ~s(id="outputs-group-repository")
  end

  test "sessions: work-context badges and the repository control need content_read", %{
    conn: conn
  } do
    html = open(log_in_user(conn, platform_operator()), "/sessions", %{})
    refute html =~ ~s(aria-label="Work projects")
    refute html =~ ~s(name="work_repository[]")
  end
end
