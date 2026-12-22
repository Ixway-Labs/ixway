defmodule IxwayWeb.FeedbackRelayTest do
  @moduledoc """
  The **Feedback and bugs** form in the signed-in shell: it says where a report
  goes, the page's LiveView relays a submission without blocking, and the
  answer comes back to the form's hook.

  Sync, because one test turns sending off through application environment.
  """
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Feedback

  @moduletag :capture_log

  setup :register_and_log_in_user

  setup do
    config = Application.get_env(:ixway, Feedback)
    on_exit(fn -> Application.put_env(:ixway, Feedback, config) end)
  end

  @report %{
    "type" => "suggestion",
    "details" => "Group the spend chart by project",
    "context" => %{"page" => "dashboard"}
  }

  test "a submission is relayed and the hook hears the receiver's id", %{conn: conn} do
    test = self()

    Req.Test.stub(Feedback, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:report, Jason.decode!(body)})
      conn |> Plug.Conn.put_status(202) |> Req.Test.json(%{"ok" => true})
    end)

    {:ok, view, html} = live(conn, ~p"/me")
    assert html =~ "Sent to feedback.test through this instance"
    assert view |> element("#feedback-ui[data-sends=true]") |> has_element?()

    render_hook(view, "feedback_submit", @report)
    render_async(view)

    assert_receive {:report,
                    %{"type" => "suggestion", "details" => "Group the spend chart by project"} =
                      report}

    assert_push_event(view, "feedback:result", %{ok: true, id: id})
    assert id == report["id"]
  end

  test "a receiver failure reaches the form as a message it can show", %{conn: conn} do
    Req.Test.stub(Feedback, &Plug.Conn.send_resp(&1, 503, ""))
    {:ok, view, _html} = live(conn, ~p"/me")

    render_hook(view, "feedback_submit", @report)
    render_async(view)

    assert_push_event(view, "feedback:result", %{ok: false, message: message})
    assert message =~ "copy the report"
  end

  test "with sending off the form offers only the copy", %{conn: conn} do
    Application.put_env(
      :ixway,
      Feedback,
      Keyword.put(Application.get_env(:ixway, Feedback), :url, "")
    )

    Req.Test.stub(Feedback, fn _conn -> flunk("sent while sending is off") end)
    {:ok, view, html} = live(conn, ~p"/me")

    assert html =~ "This instance doesn&#39;t send feedback"
    assert view |> element("#feedback-ui[data-sends=false]") |> has_element?()
    refute view |> element("#feedback-dialog button[value=submit]") |> has_element?()
    assert view |> element("#feedback-dialog button[value=copy]:not([hidden])") |> has_element?()

    render_hook(view, "feedback_submit", @report)
    render_async(view)
    assert_push_event(view, "feedback:result", %{ok: false, message: message})
    assert message =~ "doesn't send feedback"
  end
end
