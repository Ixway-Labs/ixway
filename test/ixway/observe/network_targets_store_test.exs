defmodule Ixway.Observe.NetworkTargetsStoreTest do
  @moduledoc """
  Destinations are written beside the use block's identity whether or not
  content is retained, never carry what the URL held past its host, and
  heal onto blocks stored before them (or under an older reading) when the
  history is next sent.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{ContentBlock, Envelope, NetworkTargets}

  @command "curl -H 'Authorization: Bearer sk-live-9' https://alice:pw0rd@api.example.com:8443/v1/keys?token=t0k"

  setup do
    on_exit(&Observe.sync/0)
    original = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)
    config = Application.get_env(:ixway, Ixway.Gateway, [])
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :raw_capture, false))
    :ok
  end

  defp body(id) do
    Jason.encode!(%{
      "model" => "network-store-model",
      "max_tokens" => 16,
      "messages" => [
        %{"role" => "user", "content" => "check the api"},
        %{
          "role" => "assistant",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => id,
              "name" => "Bash",
              "input" => %{"command" => @command}
            }
          ]
        },
        %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => id, "content" => "ok"}]
        }
      ]
    })
  end

  defp emit(session_id, request_body, day \\ 2) do
    requested_at = DateTime.new!(Date.new!(2026, 8, day), ~T[12:00:00.000000], "Etc/UTC")

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: request_body,
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "network-store-model",
      resolved_model: "network-store-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp block(id, type) do
    Repo.one!(from c in ContentBlock, where: c.tool_call_id == ^id and c.block_type == ^type)
  end

  test "a use block stores its destination with content off, and nothing past the host" do
    emit("network-store-1", body("toolu_net_1"))

    use_block = block("toolu_net_1", "tool_use")
    assert use_block.content_omitted
    assert is_nil(use_block.content)

    assert %{"v" => version, "targets" => [target]} = use_block.tool_network
    assert version == NetworkTargets.version()

    assert target == %{
             "category" => "http",
             "host" => "api.example.com",
             "port" => 8443,
             "scheme" => "https",
             "executed_by" => "agent",
             "confidence" => "parsed",
             "via" => "curl"
           }

    stored = Jason.encode!(use_block.tool_network)

    for secret <- ~w(sk-live-9 alice pw0rd t0k token keys Bearer) do
      refute stored =~ secret
    end

    assert is_nil(block("toolu_net_1", "tool_result").tool_network)
  end

  # An inherited block is reconsidered when its base was sent on an earlier
  # day (`Blocks.Store.put_batch/2`), as for every other backfilled column.
  test "a block stored before extraction, or under an earlier version, is read again on a later day's send" do
    emit("network-store-2", body("toolu_net_2"))
    hash = block("toolu_net_2", "tool_use").hash

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^hash), set: [tool_network: nil])
    emit("network-store-3", body("toolu_net_2"), 3)

    assert %{"targets" => [%{"host" => "api.example.com"}]} =
             block("toolu_net_2", "tool_use").tool_network

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^hash),
      set: [tool_network: %{"v" => 0, "targets" => []}]
    )

    emit("network-store-4", body("toolu_net_2"), 4)
    assert %{"v" => 1, "targets" => [_]} = block("toolu_net_2", "tool_use").tool_network
  end
end
