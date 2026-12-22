defmodule IxwayWeb.Plugs.GatewayPassthroughCredentialTest do
  @moduledoc """
  A `client_passthrough` backend reached with nothing to pass through.

  This is the shape a harness produces when the ixway virtual key is the only
  credential it sends: the plug strips that key rather than leak a gateway
  credential to a third party, so the translated path is handed no upstream
  credential at all. The answer has to say so. It previously reported
  "all candidate backends failed" with capacity status and cooled a backend
  that was never reached — sending the operator after capacity for a
  configuration fault.
  """

  use Ixway.DataCase, async: false

  @moduletag :regression

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  setup do
    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    # Cross-dialect on purpose: the client speaks Anthropic and the backend
    # speaks OpenAI Chat, so the request must translate through ReqLLM, which
    # is the only path that needs an explicit credential in hand.
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "subscription-passthrough",
          provider: :openai,
          dialect: :openai_chat,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :client_passthrough,
          models: ["gpt-testing-mini"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "passthrough-#{System.unique_integer([:positive])}"})

    %{token: token}
  end

  defp messages(token) do
    session = "passthrough-session-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "gpt-testing-mini",
        "max_tokens" => 64,
        "messages" => [%{"role" => "user", "content" => "Say hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      # The gateway key arrives on Authorization, exactly as a harness that
      # cannot send a second credential header must send it.
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    {conn, session}
  end

  test "the virtual key alone is a named misconfiguration, not exhaustion", %{token: token} do
    {conn, session} = messages(token)

    assert conn.status == 500
    body = Jason.decode!(conn.resp_body)
    assert body["error"]["message"] == "backend credentials are not configured"
    refute body["error"]["message"] =~ "candidate"

    # Never reached the wire, so the backend's health is unknown and it stays
    # in rotation for every other request.
    refute Registry.cooled_down?("subscription-passthrough")

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.http_status == 500

    assert [%{"outcome" => outcome}] = row.routing_decision["attempts"]
    assert outcome["kind"] == "skipped"
    assert outcome["reason"] == "missing_credential"
    assert outcome["backend"] == "subscription-passthrough"
    assert outcome["source"] =~ "client_passthrough"
  end
end
