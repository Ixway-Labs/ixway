defmodule Ixway.FeedbackTest do
  @moduledoc """
  The relay behind **Feedback and bugs**: what leaves the instance, which
  fields the browser cannot set, and how each receiver answer reaches the form.

  Sync, because some tests change the receiver URL and installation mode,
  which are application environment.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Ixway.Feedback

  @bug %{
    "type" => "bug",
    "details" => "  The spend chart is empty  ",
    "context" => %{
      "version" => "0.0.0-forged",
      "page" => "cfg_providers",
      "theme" => "dark",
      "layout" => "compact",
      "browser_errors" => %{"window_minutes" => 15, "events" => []},
      "hostname" => "internal.example"
    }
  }

  setup do
    config = Application.get_env(:ixway, Feedback)
    installation = Application.get_env(:ixway, Ixway.Installation)

    on_exit(fn ->
      Application.put_env(:ixway, Feedback, config)

      if installation,
        do: Application.put_env(:ixway, Ixway.Installation, installation),
        else: Application.delete_env(:ixway, Ixway.Installation)
    end)
  end

  defp receive_report(status \\ 202) do
    test = self()

    Req.Test.stub(Feedback, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:report, conn, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"ok" => status == 202})
    end)
  end

  test "a report carries the reader's words and this installation's version and deployment" do
    receive_report()
    assert {:ok, id} = Feedback.submit(@bug)
    assert_received {:report, conn, report}

    assert conn.method == "POST"
    assert conn.request_path == "/api/feedback"

    assert Plug.Conn.get_req_header(conn, "user-agent") == [
             "ixway/" <> Ixway.ReleaseVersion.current()
           ]

    assert report["id"] == id
    assert {:ok, _uuid} = Ecto.UUID.cast(id)
    assert report["schema"] == 1
    assert report["type"] == "bug"
    assert report["details"] == "The spend chart is empty"
    assert report["deployment"] == "self_hosted"
    # The browser cannot choose the version or add fields the contract lacks.
    assert report["context"]["version"] == Ixway.ReleaseVersion.current()
    refute Map.has_key?(report["context"], "hostname")
    assert report["context"]["theme"] == "dark"
  end

  test "each submission has its own id" do
    receive_report()
    assert {:ok, first} = Feedback.submit(@bug)
    assert {:ok, second} = Feedback.submit(@bug)
    refute first == second
  end

  test "a managed installation reports itself as Ixway Cloud" do
    Application.put_env(:ixway, Ixway.Installation, mode: :managed)
    receive_report()
    assert {:ok, _id} = Feedback.submit(@bug)
    assert_received {:report, _conn, %{"deployment" => "cloud"}}
  end

  test "invalid reports are refused before anything is sent" do
    Req.Test.stub(Feedback, fn _conn -> flunk("an invalid report was sent") end)

    for params <- [
          %{@bug | "type" => "praise"},
          %{@bug | "details" => "   "},
          %{@bug | "details" => 42},
          Map.delete(@bug, "type"),
          %{@bug | "details" => String.duplicate("a", 5_001)},
          # Each emoji is two UTF-16 code units, as the receiver counts them.
          %{@bug | "details" => String.duplicate("😀", 2_501)}
        ] do
      assert Feedback.submit(params) == {:error, :invalid}
    end

    receive_report()
    assert {:ok, _id} = Feedback.submit(%{@bug | "details" => String.duplicate("😀", 2_500)})
  end

  test "receiver answers map to what the form can say" do
    for {status, reason} <- [
          {429, :rate_limited},
          {400, :rejected},
          {403, :rejected},
          {503, :unavailable}
        ] do
      receive_report(status)
      assert Feedback.submit(@bug) == {:error, reason}
    end

    Req.Test.stub(Feedback, &Req.Test.transport_error(&1, :econnrefused))
    assert Feedback.submit(@bug) == {:error, :unavailable}
  end

  test "an empty URL turns sending off; another URL redirects it" do
    Req.Test.stub(Feedback, fn _conn -> flunk("sent while sending is off") end)

    for url <- [nil, ""] do
      Application.put_env(
        :ixway,
        Feedback,
        Keyword.put(Application.get_env(:ixway, Feedback), :url, url)
      )

      refute Feedback.enabled?()
      assert Feedback.destination() == nil
      assert Feedback.submit(@bug) == {:error, :disabled}
    end

    Application.put_env(
      :ixway,
      Feedback,
      Keyword.put(Application.get_env(:ixway, Feedback), :url, "https://ixway.ai/api/feedback")
    )

    assert Feedback.destination() == "Ixway Labs"

    Application.put_env(
      :ixway,
      Feedback,
      Keyword.put(
        Application.get_env(:ixway, Feedback),
        :url,
        "https://relay.example.internal/feedback"
      )
    )

    assert Feedback.destination() == "relay.example.internal"
    receive_report()
    assert {:ok, _id} = Feedback.submit(@bug)

    assert_received {:report, %{host: "relay.example.internal", request_path: "/feedback"},
                     _report}
  end
end
