defmodule Ixway.Observe.BreakThreadTest do
  @moduledoc """
  A prefix break keeps its conversation's thread (ADR-0282).

  A harness that adds a tool, or rewrites an earlier message, breaks the
  block prefix while replaying the same conversation. Identity already
  followed it across; accretion minted the whole history again as a new
  thread in the same agent, so the session showed every earlier turn once per
  break. These settle real bodies through `Settlement` and `Writer`, with
  capture off, and derive them as production does.

  Async false: the gateway config is application env.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Gateway.Keys
  alias Ixway.Observe

  alias Ixway.Observe.{
    Accretion,
    Blocks,
    Derive,
    Envelope,
    Message,
    Progress,
    Settlement,
    Tree,
    Writer
  }

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Ephemeral, LabeledTurn}

  setup do
    on_exit(&Observe.sync/0)
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, gateway) end)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, false))

    {:ok, key, _token} =
      Keys.create_key(%{name: "break-#{System.unique_integer([:positive])}", raw_capture: false})

    %{key: key}
  end

  describe "a toolset change mid-conversation" do
    test "continues the thread instead of copying it", %{key: key} do
      ids = settle_all(key, conversation(add_tool_at: 3))

      assert %{prefix_break: "tools_change", prefix_parent_id: nil} = ledger(ids[3])

      # Two user turns, each minted once, by the request that first sent it.
      assert [first, second] = boundaries()
      assert first.first_request_id == ids[1]
      assert second.first_request_id == ids[3]

      # The break root's thread is its reference's plus what it added, and
      # every message in the agent exists once.
      assert thread_identities(ids[3]) == thread_identities(ids[2]) ++ minted_by(ids[3])
      assert duplicate_identities() == []
    end
  end

  describe "the last turn's label" do
    test "is pinned to the stored turn its response finished", %{key: key} do
      exchanges = conversation(add_tool_at: 3)
      ids = settle_all(key, exchanges)

      # Configured after settling, so the writer's own labeling tasks do not
      # race the label this test makes.
      Application.put_env(:ixway, Extract, backend: ExtractStubBackend)
      on_exit(fn -> Application.delete_env(:ixway, Extract) end)
      second = Enum.find(exchanges, &(&1.seq == 2))

      {:ok, finished} =
        Ephemeral.finished_turn(second.body, Blocks.walk_response(second.response["content"]))

      assert :labeled = Ephemeral.label(ExtractStubBackend, finished, ids[2], "finished")

      # Turn 1 is the turn request 2's response ended, so its stored row is
      # the one that carries the label.
      [turn_one, _turn_two] = boundary_ids()
      assert %LabeledTurn{} = Repo.get_by(LabeledTurn, turn_id: turn_one)
    end
  end

  describe "a rewritten system message (OpenAI chat)" do
    test "reuses every message that still matches and mints only the rewrite", %{key: key} do
      ids = settle_all(key, chat_conversation())

      assert ledger(ids[2]).prefix_parent_id == nil
      # Two user turns, each minted once; the rewritten system message is new
      # content and is minted again, as it should be.
      assert [first, second] = boundaries()
      assert first.first_request_id == ids[1]
      assert second.first_request_id == ids[2]
      assert [%{turn_boundary: false}] = Repo.all(minted(ids[2], seq: 0))
      assert duplicate_identities(except_seq: 0) == []
    end

    test "the tree numbers user turns, and the leading system prompt is not one", %{key: key} do
      ids = settle_all(key, chat_conversation())

      # The system messages precede every boundary, so they carry no turn and
      # can never be labeled. Drawn as "turn 1" they read as an unlabeled first
      # turn in every chat-completions session.
      turns =
        ids[2]
        |> session_id()
        |> Tree.compute()
        |> Enum.filter(&(&1.kind == "turn"))
        |> Enum.sort_by(& &1.sort_key)

      assert Enum.map(turns, &{&1.name, &1.ref_kind, &1.ref_id}) == [
               {"system prompt", nil, nil}
               | for({id, n} <- Enum.with_index(boundary_ids(), 1), do: {"turn #{n}", "turn", id})
             ]
    end
  end

  # -- the conversation ------------------------------------------------------

  # Request 1 opens turn 1 and asks for a tool; request 2 returns the result
  # and the reply finishes turn 1; request 3 opens turn 2.
  defp conversation(opts) do
    opener = user("fix the flaky login test")
    call = assistant([text("Reading the test."), tool_use("toolu_1", "Read")])
    result = %{"role" => "user", "content" => [tool_result("toolu_1", "test body")]}
    reply = assistant([text("Fixed the session plug.")])

    [
      {1, [opener], call},
      {2, [opener, call, result], reply},
      {3, [opener, call, result, reply, user("now ship it")], assistant([text("Shipped.")])}
    ]
    |> Enum.map(fn {seq, messages, response} ->
      %{
        seq: seq,
        body: body(messages, seq, opts),
        response: response
      }
    end)
  end

  # The Lemieux shape: the system prompt rides as message 0, and the harness
  # rewrites it (and adds a tool) between turns.
  defp chat_conversation do
    system = fn text -> %{"role" => "system", "content" => text} end
    opener = %{"role" => "user", "content" => "fix the flaky login test"}
    reply = %{"role" => "assistant", "content" => "Fixed the session plug."}
    next = %{"role" => "user", "content" => "now ship it"}

    [
      %{
        seq: 1,
        dialect: :openai_chat,
        response: "Fixed the session plug.",
        body: chat_body([system.("You are a coding agent."), opener], ["Read"])
      },
      %{
        seq: 2,
        dialect: :openai_chat,
        response: "Shipped.",
        body:
          chat_body([system.("You are a coding agent. Today is Friday."), opener, reply, next], [
            "Read",
            "Glob"
          ])
      }
    ]
  end

  defp chat_body(messages, tools) do
    %{
      "model" => "break-model",
      "max_tokens" => 256,
      "messages" => messages,
      "tools" =>
        for name <- tools do
          %{
            "type" => "function",
            "function" => %{
              "name" => name,
              "description" => "#{name} a file.",
              "parameters" => %{"type" => "object"}
            }
          }
        end
    }
  end

  defp body(messages, seq, opts) do
    tools =
      [tool("Read")] ++ if(seq >= (opts[:add_tool_at] || 99), do: [tool("Glob")], else: [])

    system =
      if seq >= (opts[:rewrite_system_at] || 99),
        do: "You are a coding agent. Today is Friday.",
        else: "You are a coding agent."

    %{
      "model" => "break-model",
      "max_tokens" => 256,
      "system" => system,
      "tools" => tools,
      "messages" => messages
    }
  end

  defp tool(name),
    do: %{
      "name" => name,
      "description" => "#{name} a file.",
      "input_schema" => %{"type" => "object"}
    }

  defp text(t), do: %{"type" => "text", "text" => t}
  defp user(t), do: %{"role" => "user", "content" => [text(t)]}
  defp assistant(blocks), do: %{"role" => "assistant", "content" => blocks}

  defp tool_use(id, name),
    do: %{"type" => "tool_use", "id" => id, "name" => name, "input" => %{"path" => "test.exs"}}

  defp tool_result(id, content),
    do: %{"type" => "tool_result", "tool_use_id" => id, "content" => content}

  # -- settling and deriving -------------------------------------------------

  defp settle_all(key, exchanges) do
    ids =
      for exchange <- exchanges, into: %{} do
        settlement = Settlement.prepare(envelope(key, exchange))
        Progress.accept()
        :ok = Writer.commit([settlement])
        {exchange.seq, request_id(exchange.seq)}
      end

    for seq <- Enum.sort(Map.keys(ids)), do: derive(ids[seq])
    ids
  end

  defp envelope(key, %{dialect: :openai_chat, seq: seq, body: body, response: reply}) do
    %{
      anthropic_envelope(key, seq, body)
      | ingress_dialect: :openai_chat,
        path: "/v1/chat/completions",
        response_body:
          Jason.encode!(%{
            "choices" => [
              %{
                "index" => 0,
                "finish_reason" => "stop",
                "message" => %{"role" => "assistant", "content" => reply}
              }
            ],
            "usage" => %{"prompt_tokens" => 100 * seq, "completion_tokens" => 10}
          })
    }
  end

  defp envelope(key, %{seq: seq, body: body, response: response}) do
    %{
      anthropic_envelope(key, seq, body)
      | response_body:
          Jason.encode!(%{
            "content" => response["content"],
            "role" => "assistant",
            "stop_reason" => "end_turn",
            "usage" => %{"input_tokens" => 100 * seq, "output_tokens" => 10}
          })
    }
  end

  defp anthropic_envelope(key, seq, body) do
    at = DateTime.add(~U[2026-11-06 17:00:00.000000Z], seq * 10, :second)

    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: DateTime.add(at, 2, :second),
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      session: %{id: "break-session", agent_id: nil, parent: nil, source: "client_header"},
      request_body: Jason.encode!(body),
      requested_model: "break-model",
      resolved_model: "break-model",
      backend_id: "b",
      egress_path: :passthrough
    }
  end

  defp request_id(seq) do
    at = DateTime.add(~U[2026-11-06 17:00:00.000000Z], seq * 10, :second)

    Repo.one!(
      from r in "gateway_requests",
        where: r.requested_at == ^at,
        select: type(r.id, Ecto.UUID)
    )
  end

  defp derive(id), do: :ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  # -- reading the result ----------------------------------------------------

  defp ledger(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == type(^id, :binary_id),
        select: %{
          prefix_break: r.prefix_break,
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          thread_parent_id: type(r.thread_parent_id, Ecto.UUID)
        }
    )
  end

  defp session_id(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == type(^id, :binary_id),
        select: type(r.derived_session_id, Ecto.UUID)
    )
  end

  defp boundaries do
    Repo.all(
      from m in Message,
        where: m.turn_boundary,
        order_by: [m.seq, m.inserted_at],
        select: %{first_request_id: type(m.first_request_id, Ecto.UUID), seq: m.seq}
    )
  end

  defp boundary_ids do
    Repo.all(
      from m in Message,
        where: m.turn_boundary,
        order_by: [m.seq, m.inserted_at],
        select: type(m.id, Ecto.UUID)
    )
  end

  defp thread_identities(request_id),
    do: request_id |> Accretion.thread_rows() |> Enum.map(& &1.identity)

  defp minted_by(request_id) do
    Repo.all(
      from m in Message,
        where: m.first_request_id == type(^request_id, :binary_id),
        order_by: m.seq,
        select: m.identity
    )
  end

  defp minted(request_id, seq: seq) do
    from m in Message,
      where: m.first_request_id == type(^request_id, :binary_id) and m.seq == ^seq,
      select: %{turn_boundary: m.turn_boundary}
  end

  defp duplicate_identities(opts \\ []) do
    except = Keyword.get(opts, :except_seq)

    Repo.all(
      from m in Message,
        where: ^if(except, do: dynamic([m], m.seq != ^except), else: true),
        group_by: [m.agent_id, m.identity],
        having: count() > 1,
        select: m.identity
    )
  end
end
