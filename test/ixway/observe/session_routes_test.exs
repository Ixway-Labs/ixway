defmodule Ixway.Observe.SessionRoutesTest do
  @moduledoc """
  `Sessions.routes/1`: what the replay is told about how each request was
  routed, and what it is never told.
  """

  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Observe.Sessions
  alias Ixway.Repo

  setup_all do
    %{snapshot: Ixway.TreeSnapshot.build()}
  end

  setup %{snapshot: snapshot} do
    session_id = Ixway.TreeSnapshot.restore(snapshot)

    ids =
      Repo.all(
        from r in "gateway_requests",
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          order_by: r.requested_at,
          select: type(r.id, Ecto.UUID)
      )

    %{session_id: session_id, ids: ids}
  end

  defp decide!(id, decision) do
    Repo.update_all(from(r in "gateway_requests", where: r.id == type(^id, :binary_id)),
      set: [routing_decision: decision]
    )
  end

  test "each attempt is its model, its outcome and a short reason, never a rendered exception",
       %{session_id: session_id, ids: [id | _]} do
    exception =
      ~S|%ReqLLM.Error.API.Request{reason: "timeout", request_body: "{\"messages\": | <>
        ~S|[{\"role\": \"user\", \"content\": \"a private prompt\"}]}"}|

    decide!(id, %{
      "intent" => "ixway/frontier",
      "reason" => "declared_order",
      "strategy" => %{"module" => "Ixway.Gateway.Routing.Live", "mode" => "enforce"},
      "fallback" => nil,
      "scores" => Enum.map(1..50, &%{"score" => &1 / 50}),
      "attempts" => [
        %{
          "target" => %{"model" => "luna"},
          "outcome" => %{"kind" => "capacity", "reason" => "codex_account_unavailable"}
        },
        %{
          "target" => %{"model" => "glm"},
          "outcome" => %{"kind" => "connect_error", "reason" => exception}
        },
        %{
          "target" => %{"model" => "kimi"},
          "outcome" => %{"kind" => "upstream_error", "http_status" => 429}
        },
        %{"target" => %{"model" => "flash"}, "outcome" => ":relayed"}
      ]
    })

    route = Map.fetch!(Sessions.routes(session_id), id)

    assert route.intent == "ixway/frontier"
    assert route.reason == "declared_order"
    assert route.strategy == "Ixway.Gateway.Routing.Live"
    assert route.mode == "enforce"
    refute route.fallback?

    assert route.attempts == [
             ["luna", "capacity", nil, "codex_account_unavailable"],
             ["glm", "connect_error", nil, nil],
             ["kimi", "upstream_error", "429", nil],
             ["flash", "relayed", nil, nil]
           ]

    refute inspect(route) =~ "private prompt"
  end

  test "a strategy that fell back says so, and a decision with no attempts has none",
       %{session_id: session_id, ids: [id | _]} do
    decide!(id, %{"reason" => "strategy", "fallback" => %{"reason" => "cold_cache"}})

    assert %{fallback?: true, attempts: []} = Map.fetch!(Sessions.routes(session_id), id)
  end

  test "a request's output is profiled by kind: reported reasoning, text and tool calls",
       %{session_id: session_id, ids: [id, other | _]} do
    blocks =
      Repo.all(
        from cb in Ixway.Observe.ContentBlock,
          where: cb.block_type in ["text", "tool_use"],
          order_by: cb.hash,
          select: %{
            hash: cb.hash,
            type: cb.block_type,
            token_len: cb.token_len,
            char_len: cb.char_len
          }
      )

    text = Enum.find(blocks, &(&1.type == "text"))
    tool = Enum.find(blocks, &(&1.type == "tool_use"))
    assert text && tool, "the corpus stores text and tool_use blocks — the profile is vacuous"

    Repo.insert_all(
      Ixway.Observe.RequestBlock,
      for {block, position} <- Enum.with_index([text, tool]) do
        %{
          gateway_request_id: id,
          position: position,
          direction: "output",
          section: "messages",
          message_index: 0,
          block_index: position,
          block_hash: block.hash,
          prefix_visible: true
        }
      end
    )

    Repo.update_all(from(r in "gateway_requests", where: r.id == type(^id, :binary_id)),
      set: [usage: %{"output_tokens" => 900, "reasoning_tokens" => 700}]
    )

    weight = fn block -> block.token_len || div(block.char_len || 0, 4) end
    profile = Sessions.output_profile(session_id)

    assert profile[id] == %{reasoning: 700, text: weight.(text), tool: weight.(tool)}
    # A request with no output walk and no reported reasoning profiles as nothing.
    assert profile[other] == %{reasoning: 0, text: 0, tool: 0}
  end

  test "a request routed before decisions were recorded is absent", %{
    session_id: session_id,
    ids: [first, second | _]
  } do
    Repo.update_all(from(r in "gateway_requests"), set: [routing_decision: nil])
    decide!(first, %{"reason" => "explicit_model", "attempts" => []})

    routes = Sessions.routes(session_id)
    assert Map.has_key?(routes, first)
    refute Map.has_key?(routes, second)
  end
end
