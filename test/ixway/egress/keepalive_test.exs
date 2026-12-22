defmodule Ixway.Egress.KeepaliveTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias Ixway.ClientContract
  alias Ixway.Egress.Keepalive
  alias Ixway.Operator.Settings

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)
    %{gateway: original}
  end

  test "only streamed requests in an SSE dialect get an interval", %{gateway: gateway} do
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :stream_keepalive_ms, 15))

    assert Keepalive.interval_for(true, :anthropic) == 15
    assert Keepalive.interval_for(true, :responses) == 15
    assert Keepalive.interval_for(false, :anthropic) == nil
    assert Keepalive.interval_for(nil, :openai_chat) == nil
    assert Keepalive.interval_for(true, :system_one) == nil

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :stream_keepalive_ms, 0))
    assert Keepalive.interval_for(true, :anthropic) == nil
  end

  test "the published streaming contract states the shipped default and line", %{
    gateway: gateway
  } do
    Application.put_env(:ixway, Ixway.Gateway, Keyword.delete(gateway, :stream_keepalive_ms))

    published = ClientContract.streaming()["keepalive"]

    assert {:ok, %{source: :default, value: default}} =
             Settings.resolve("gateway.stream_keepalive_ms")

    assert published["default_interval_ms"] == default
    assert published["line"] <> "\n\n" == Keepalive.comment()
  end

  test "a commit sends the status line and one comment, and remembers the dialect" do
    {:ok, conn} = Keepalive.commit(conn(:post, "/v1/messages"), :anthropic)

    assert conn.status == 200
    assert conn.state == :chunked
    assert Keepalive.committed_dialect(conn) == :anthropic
    assert Plug.Conn.get_resp_header(conn, "content-type") |> hd() =~ "text/event-stream"
    assert conn.resp_body == Keepalive.comment()
    # An uncommitted conn names no dialect, so the gateway answers it normally.
    assert Keepalive.committed_dialect(conn(:post, "/v1/messages")) == nil
  end

  test "an error on a committed response is the dialect's in-band event" do
    {:ok, anthropic} = Keepalive.commit(conn(:post, "/v1/messages"), :anthropic)

    upstream = ~s({"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}})
    anthropic = Keepalive.error_frame(anthropic, upstream)
    assert anthropic.resp_body =~ "event: error\ndata: "
    assert anthropic.resp_body =~ "Overloaded"

    {:ok, chat} = Keepalive.commit(conn(:post, "/v1/chat/completions"), :openai_chat)
    chat = Keepalive.error_frame(chat, %{"error" => %{"message" => "no slot", "type" => "x"}})
    assert chat.resp_body =~ ~s(data: {"error")
    refute chat.resp_body =~ "[DONE]"

    # Bytes that are not a JSON object still reach the client as a message.
    {:ok, responses} = Keepalive.commit(conn(:post, "/v1/responses"), :responses)
    responses = Keepalive.error_frame(responses, "upstream said: bad gateway")
    assert responses.resp_body =~ "event: error"
    assert responses.resp_body =~ "upstream said: bad gateway"
  end
end
