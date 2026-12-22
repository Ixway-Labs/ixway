defmodule IxwayWeb.EndpointCredentialLogTest do
  # Logger's level is global, so these tests cannot run concurrently.
  use IxwayWeb.ConnCase, async: false
  import ExUnit.CaptureLog

  @marker "synthetic-one-time-credential-0123456789"

  # Debug also covers Phoenix's "Processing with ... Parameters" lines.
  test "paths that end in a one-time credential leave no request or parameter line" do
    for path <- [
          "/users/log-in/" <> @marker,
          "/users/settings/confirm-email/" <> @marker,
          "/configure/mcp-changes/credential/" <> @marker
        ] do
      logs = debug_logs(fn -> get(build_conn(), path) end)
      refute logs =~ @marker, "#{path} was logged"
    end

    assert debug_logs(fn -> get(build_conn(), "/configure/mcp-changes") end) =~
             "GET /configure/mcp-changes"
  end

  test "a page path in LiveView connect or redirect parameters is filtered" do
    path = "/configure/mcp-changes/credential/" <> @marker

    assert Phoenix.Logger.filter_values(%{"browser_path" => path, "return_to" => path}) == %{
             "browser_path" => "[FILTERED]",
             "return_to" => "[FILTERED]"
           }
  end

  defp debug_logs(request) do
    capture_log([level: :debug], fn ->
      previous_level = Logger.level()
      Logger.configure(level: :debug)

      try do
        request.()
      after
        Logger.configure(level: previous_level)
      end
    end)
  end
end
