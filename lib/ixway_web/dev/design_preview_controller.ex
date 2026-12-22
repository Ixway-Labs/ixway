defmodule IxwayWeb.Dev.DesignPreviewController do
  @moduledoc """
  Serves one design-system card preview with the app's stylesheet applied.

  Dev-only: it is routed under `/dev/design/preview/:card` inside the
  `dev_routes` block and exists for the iframes in `IxwayWeb.Dev.DesignCatalogLive`.
  The card must be one of `IxwayWeb.Dev.DesignCards.names/0`; the request's
  string is only ever compared against that listing, never joined into a path.

  The preview file is a standalone document that relies on the app's CSS
  variables. This adds the stylesheet link and the `data-theme` the `theme`
  query param names (`dark` by default), and drops any off-origin `<link>`,
  because the CSP is `default-src 'self'`.
  """

  use IxwayWeb, :controller

  alias IxwayWeb.Dev.DesignCards

  # The path comes from `DesignCards.fetch_preview/1`, which only returns a
  # file under the components directory for a name found in its listing, and
  # the body is a committed repo file, not request input; the only request
  # value that reaches the page is `theme`, narrowed to two literals.
  # sobelow_skip ["Traversal.FileModule", "XSS.SendResp"]
  @doc "Renders the card's preview, or 404."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"card" => card} = params) do
    case DesignCards.fetch_preview(card) do
      {:ok, path} ->
        theme = if params["theme"] == "light", do: "light", else: "dark"

        conn
        |> put_resp_content_type("text/html")
        |> send_resp(200, document(File.read!(path), theme))

      :error ->
        send_resp(conn, 404, "No such design card")
    end
  end

  defp css, do: ~s(<link rel="stylesheet" href="#{~p"/assets/css/app.css"}">)

  defp document(source, theme) do
    source
    |> String.replace(~r/<link\b[^>]*https?:\/\/[^>]*>/i, "")
    |> inject(theme)
  end

  defp inject(source, theme) do
    if source =~ ~r/<html\b/i do
      source
      |> String.replace(~r/<html\b[^>]*>/i, ~s(<html data-theme="#{theme}">), global: false)
      |> String.replace(~r/<head\b[^>]*>/i, "\\0" <> css(), global: false)
    else
      ~s(<!doctype html><html data-theme="#{theme}"><head><meta charset="utf-8">#{css()}</head><body>#{source}</body></html>)
    end
  end
end
