defmodule IxwayWeb.ErrorHTML do
  @moduledoc """
  The pages a browser gets when a request fails before, or instead of,
  reaching a LiveView: an unknown URL, a crash in a first render, a
  rejected form post.

  `render_errors` renders these with `layout: false`, so each template is a
  whole document and depends on nothing that could itself be the failure:
  no LiveView, no layout, no `@current_scope` or other request assigns, no
  database. The only things it reaches for are the two static bundles the
  root layout also loads (`app.css` for the brand, `theme.js` so the page
  wears the reader's chosen theme), and a page that loses both still reads
  as a plain document with a working link home.

  404 and 500 have their own templates in `error_html/`; every other status
  (a 400 from a malformed body, a 403 from a stale CSRF token) falls through
  to `render/2` and gets the same page with the status's own name.

  See config/config.exs.
  """
  use IxwayWeb, :html

  embed_templates "error_html/*"

  @doc "Renders the standalone status page for an error without a dedicated template."
  @spec render(template :: String.t(), assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def render(template, _assigns) do
    status = template |> String.split(".") |> List.first()

    error_page(%{
      status: status,
      title: Phoenix.Controller.status_message_from_template(template),
      message: "The gateway could not complete this request."
    })
  end

  attr :status, :string, required: true
  attr :title, :string, required: true
  attr :message, :string, required: true

  defp error_page(assigns) do
    # The middle digit is the one the design lights; a status that is not
    # three digits long reads whole.
    code =
      case String.graphemes(assigns.status) do
        [first, middle, last] -> %{first: first, middle: middle, last: last}
        _other -> %{first: assigns.status, middle: "", last: ""}
      end

    # `render/2` calls this with a plain map, so no `assign/3`.
    assigns = Map.put(assigns, :code, code)

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{@title} · ixway</title>
        <link rel="icon" href={~p"/favicon.ico"} sizes="32x32" />
        <link rel="icon" href={~p"/images/icons/favicon.svg"} type="image/svg+xml" />
        <link rel="stylesheet" href={~p"/assets/css/app.css"} />
        <script type="text/javascript" src={~p"/assets/js/theme.js"}>
        </script>
      </head>
      <body class="bg-base-200 text-base-content antialiased">
        <main class="ix-errpage ix-canvas min-h-dvh">
          <div>
            <a href={~p"/"} class="inline-block">
              <IxwayWeb.Logo.lockup_stacked />
            </a>
            <p class="ix-errcode tabular-nums">
              <span class="sr-only">{@status}</span>
              <i aria-hidden="true" class="not-italic">{@code.first}<span>{@code.middle}</span>{@code.last}</i>
            </p>
            <h1>{@title}</h1>
            <p>{@message}</p>
            <div class="mt-4">
              <a id="error-home" href={~p"/"} class="btn btn-primary btn-sm">
                Back to the dashboard
              </a>
            </div>
            <p class="mt-6"><.source_link /></p>
          </div>
        </main>
      </body>
    </html>
    """
  end
end
