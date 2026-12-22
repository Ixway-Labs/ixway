defmodule IxwayWeb.Plugs.CodeReloader do
  @moduledoc """
  `Phoenix.CodeReloader`, with a machine client's half of the contract kept.

  ## What it fixes

  `Phoenix.CodeReloader.call/2` answers a failed compile by *sending* an HTML
  page under a 500 and halting. It never raises, so `debug_errors`,
  `render_errors` and `IxwayWeb.ErrorJSON` all sit downstream of a decision
  already made, and the plug is mounted above `IxwayWeb.Plugs.Gateway`, so the
  gateway's own JSON error surface never runs either.

  The result: a client streaming through the dev gateway can get an HTML
  compile-error page for a half-written LiveView in a file its request never
  touched, read it as a server error, and end a long run. Nothing about that
  failure is the client's to recover from, and nothing in the response says it
  is transient.

  ## What it does instead

  For a machine path (`IxwayWeb.MachineApi.machine?/1`) a failed compile is a
  **retryable** JSON refusal carrying `retry-after`, because that is what it
  is: the tree does not compile *yet*, and in the editing loop this plug exists
  to serve, it usually compiles seconds later. A client that retries rides out
  a mid-save reload; a client that exhausts its retries still surfaces a real
  compile error, with the compiler's own first line in the message rather than
  a page to scrape.

  Every other path — the dashboard, LiveView, `/dev/dashboard` — is delegated
  to `Phoenix.CodeReloader` untouched, because a developer looking at a browser
  wants the HTML page with the full transcript. Delegating rather than
  reimplementing also means one compile attempt per request on both branches,
  and no copy of a private template to keep current.

  ## Why not simply mount the reloader below the gateway

  Because gateway edits would stop hot-reloading, and the dev server also
  serves proxied traffic — editing `lib/ixway/egress` and having the next
  proxied request run it is the loop. The endpoint already made the narrower version of this
  move for `Phoenix.Ecto.CheckRepoStatus`, which was remounted below the
  gateway because it put a Postgres round trip in front of every proxied
  request; code reloading is the case where the plug has to stay above and
  behave instead.

  Mounted only under `code_reloading?`, so this is a development concern
  exclusively. It is still unit-tested in every environment: the `:reloader`
  option `Phoenix.CodeReloader.init/1` installs is injectable, which is the
  whole reason the outcome can be asserted without a broken tree.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Ixway.Dialect
  alias IxwayWeb.{ErrorEnvelope, MachineApi}

  # One interval short enough that a finished edit is picked up on the next
  # attempt, long enough that a client's retries are not all spent inside a
  # single compile. The client's retry budget decides whether a persistent
  # failure surfaces; this only decides how fast it asks again.
  @retry_after_seconds 2

  @ansi ~r/\e\[[0-9;]*m/
  @compiling ~r/^Compiling \d+ file/
  @max_message_bytes 300

  @impl true
  def init(opts), do: Phoenix.CodeReloader.init(opts)

  @impl true
  def call(%Plug.Conn{} = conn, opts) do
    if MachineApi.machine?(conn.request_path) do
      reload_or_refuse(conn, opts)
    else
      Phoenix.CodeReloader.call(conn, opts)
    end
  end

  defp reload_or_refuse(conn, opts) do
    case opts[:reloader].(conn.private.phoenix_endpoint, opts) do
      :ok -> conn
      {:error, output} -> refuse(conn, output)
    end
  end

  defp refuse(conn, output) do
    message = summarize(output)

    Logger.warning(
      "ixway refused #{conn.method} #{conn.request_path} while the tree does not compile: " <>
        message
    )

    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> refusal(message)
    |> halt()
  end

  # ixway's own surfaces take its envelope, as a 503 they retry after the
  # header (ADR-0136). A dialect path keeps its vendor's: the dialect owns the
  # pairing of kind to status, so an Anthropic client gets the 529 its SDK
  # already retries and an OpenAI-shaped one gets 503. Picking a single status
  # for both would put an Anthropic envelope behind a code Anthropic never
  # sends it with.
  defp refusal(conn, message) do
    if MachineApi.dialect?(conn.request_path) do
      {status, body} = dialect(conn).error_body(:overloaded_error, message, nil)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    else
      ErrorEnvelope.reply(
        conn,
        :unavailable,
        "Ixway is reloading its code and cannot answer yet; retry after the retry-after " <>
          "interval. The compiler reported: " <> message
      )
    end
  end

  defp dialect(conn),
    do:
      if(MachineApi.anthropic?(conn.request_path),
        do: Dialect.Anthropic,
        else: Dialect.OpenAIChat
      )

  # The compiler's output is a console transcript: ANSI colour, a "Compiling N
  # files" banner, the error, and usually a stack of context. A client renders a
  # message, not a transcript, so this keeps the two lines that name the failure
  # and its location. The full text is already on the server's stdout, which is
  # where an operator is looking anyway.
  defp summarize(output) when is_binary(output) do
    output
    |> String.replace(@ansi, "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.match?(&1, @compiling)))
    |> Enum.take(2)
    |> Enum.join(" ")
    |> truncate()
  end

  defp summarize(_output), do: "the server is recompiling and does not currently build"

  defp truncate(""), do: "the server is recompiling and does not currently build"

  defp truncate(message) when byte_size(message) > @max_message_bytes,
    do: binary_part(message, 0, @max_message_bytes) <> "…"

  defp truncate(message), do: message
end
