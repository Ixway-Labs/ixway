defmodule Ixway.Observe.NetworkSpecificsStoredTest do
  @moduledoc """
  The session page's specifics come from the reading stored at the block
  walk, with no content retained, and a provider search's result block adds
  where its results came from.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.{ContentBlock, NetworkSpecifics, ToolCall}
  alias Ixway.TreeCorpus

  test "reads a call's stored reading without retained content" do
    session_id = TreeCorpus.seed_and_derive()

    call =
      Repo.one!(from t in ToolCall, where: t.session_id == ^session_id, limit: 1, order_by: t.id)

    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
      set: [
        content: nil,
        content_omitted: true,
        tool_asked: %{
          "v" => 1,
          "facts" => %{"allowed_domains" => ["hexdocs.pm"]},
          "text" => %{"query" => "beam gateway latency"}
        }
      ]
    )

    assert NetworkSpecifics.for_calls(session_id, [call.id]) == %{
             call.id => %{query: "beam gateway latency", allowed_domains: ["hexdocs.pm"]}
           }

    # Another session's id reads nothing.
    assert NetworkSpecifics.for_calls(Ecto.UUID.generate(), [call.id]) == %{}

    # Withheld text shows the facts alone.
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.use_block_hash),
      set: [
        tool_asked: %{
          "v" => 1,
          "facts" => %{"allowed_domains" => ["hexdocs.pm"]},
          "withheld" => true
        }
      ]
    )

    assert NetworkSpecifics.for_calls(session_id, [call.id]) == %{
             call.id => %{allowed_domains: ["hexdocs.pm"]}
           }

    # A provider search's result block says where its results came from.
    Repo.update_all(from(c in ContentBlock, where: c.hash == ^call.result_block_hash),
      set: [
        block_type: "web_search_tool_result",
        tool_asked: %{
          "v" => 1,
          "facts" => %{"result_count" => 8, "result_hosts" => ["hexdocs.pm"]}
        }
      ]
    )

    assert %{result_count: 8, result_hosts: ["hexdocs.pm"]} =
             NetworkSpecifics.for_calls(session_id, [call.id])[call.id]
  end
end
