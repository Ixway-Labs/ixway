defmodule IxwayWeb.CSPTest do
  @moduledoc """
  The Content-Security-Policy, and the trap it sets.

  There is no `script-src`, so scripts fall back to `default-src 'self'` and
  **inline `<script>` never runs**. That is the intended posture, and the
  failure mode is what makes it worth a test: the browser refuses the script
  and the server still returns a normal 200, so nothing server-side notices.
  It cost a dead theme toggle for the entire life of the repo.

  The dev-only Tidewave exception is resolved at compile time, so a production
  build cannot carry it even by misconfiguration.
  """

  use IxwayWeb.ConnCase, async: true

  test "is sent on browser responses and keeps the default-src floor", %{conn: conn} do
    conn = get(conn, ~p"/users/log-in")

    [policy] = get_resp_header(conn, "content-security-policy")

    assert policy =~ "default-src 'self'"
    assert policy =~ "connect-src 'self' ws: wss:"

    # Directives that do not fall back to default-src are named explicitly.
    directives = policy |> String.split(";") |> Enum.map(&String.trim/1)

    for directive <- [
          "base-uri 'self'",
          "form-action 'self'",
          "object-src 'none'",
          "frame-ancestors 'self'"
        ] do
      assert directive in directives
    end

    # Styles need it (Tailwind injects), scripts deliberately do not get it.
    assert policy =~ "style-src 'self' 'unsafe-inline'"
    refute policy =~ "https://tidewave.ai"

    # Parsed, not string-matched. `refute policy =~ "script-src 'self'
    # 'unsafe-inline'"` passed for any other ordering or any wildcard source —
    # `script-src * 'unsafe-inline'` sailed straight through it.
    script_src =
      policy
      |> String.split(";")
      |> Enum.map(&String.trim/1)
      |> Enum.find(&String.starts_with?(&1, "script-src"))

    # Outside dev there is no script-src at all: `default-src 'self'` is the
    # floor scripts inherit. Either way, whichever directive governs scripts
    # must not permit inline, eval, or a wildcard origin.
    governing =
      script_src ||
        policy
        |> String.split(";")
        |> Enum.map(&String.trim/1)
        |> Enum.find(&String.starts_with?(&1, "default-src"))

    assert governing, "nothing governs script sources"
    refute governing =~ "unsafe-inline"
    refute governing =~ "unsafe-eval"
    refute governing =~ "*"
  end

  test "the theme script is same-origin, which is what makes it run at all" do
    # It lives in its own bundle rather than inline precisely because 'self'
    # authorizes a file and never authorizes inline script.
    assert File.exists?("assets/js/theme.js")

    root = File.read!("lib/ixway_web/components/layouts/root.html.heex")

    assert root =~ ~s(src={~p"/assets/js/theme.js"})

    # No inline script block survives in the layout — it would silently no-op.
    # Matching only `<script>\n` missed `<script type="module">` and any
    # single-line block, which are the shapes someone would actually add.
    refute root =~ ~r/<script(?![^>]*\bsrc=)[^>]*>/
  end
end
