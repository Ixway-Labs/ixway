defmodule IxwayWeb.ErrorHTMLTest do
  use IxwayWeb.ConnCase, async: true

  # Bring render_to_string/4 for testing custom views
  import Phoenix.Template, only: [render_to_string: 4]

  defp page(template), do: render_to_string(IxwayWeb.ErrorHTML, template, "html", [])

  defp home_link(html) do
    html |> LazyHTML.from_document() |> LazyHTML.query(~s(a#error-home[href="/"]))
  end

  test "renders 404.html as a page that says so and leads home" do
    html = page("404")

    assert html =~ "<title>Page not found · ixway</title>"
    assert html =~ "404"
    assert home_link(html) |> LazyHTML.text() =~ "Back to the dashboard"
  end

  test "renders 500.html as a page that says so and leads home" do
    html = page("500")

    assert html =~ "Something failed on the gateway"
    assert html =~ "500"
    assert home_link(html) |> LazyHTML.text() =~ "Back to the dashboard"
  end

  # The pages cannot lean on a request's assigns: the failure being rendered
  # may be the thing that would have produced them.
  test "needs no assigns, and any other status gets the same page under its own name" do
    html = page("403")

    assert html =~ "Forbidden"
    assert home_link(html) |> Enum.count() == 1
  end
end
