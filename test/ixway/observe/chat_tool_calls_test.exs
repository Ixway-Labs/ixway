defmodule Ixway.Observe.ChatToolCallsTest do
  @moduledoc """
  A Chat Completions agent loop, end to end through the observation plane
  (ADR-0113).

  This is the shape that produced **nothing**: on one deployment a Lemieux
  session of eleven requests walked its `delegate` calls into one shared
  27-character block (`{"text":"","type":"text"}`, every assistant turn of the
  session pointing at it), hashed each answer as opaque text with its `tool_call_id`
  discarded, and wrote zero `tool_calls` rows. Everything downstream of the
  tool-call layer — spawn lineage, call labelling, outputs — was dark for the
  dialect, and `mix ixway.audit` could not see it either, because its coverage
  finding counts `tool_result` blocks and this dialect produced none.

  So the assertions here are deliberately about rows in tables rather than
  about the projection in isolation: the projection has its own unit tests,
  and what went wrong was that nothing joined it to the plane.

  `async: false` because every test here seeds the *same* body: blocks are
  content-addressed, so concurrent seeds contend on identical `content_blocks`
  primary keys and deadlock — the reason the corpus modules share a group.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, Agent, Blocks, ContentBlock, SessionAgents, ToolCall}
  alias Ixway.Observe.Blocks.Store

  @brief "inspect the working tree and report findings"

  describe "a delegate round trip" do
    test "pairs both halves and names the tool" do
      session = seed_session()

      first = seed_request(session, body: turn_one("delegate"))
      second = seed_request(session, body: turn_two())

      accrete!(first)
      accrete!(second)

      assert [call] = Repo.all(ToolCall)
      assert call.tool_name == "delegate"
      assert call.tool_use_id == "call_delegate_1"

      # Both halves, which is what "paired" means: the assistant turn that
      # issued it and the answer that came back.
      assert call.use_message_id
      assert call.result_message_id
      # A Chat tool message states no outcome, and this answer follows no
      # convention that does: unknown, never success (ADR-0285).
      assert call.is_error == nil

      # The brief, hashed from bytes in hand at absorption, under the default
      # `prompt` path — the call states it at `input.prompt` here.
      assert call.prompt_sha256s == [:crypto.hash(:sha256, @brief)]
    end

    test "the assistant turn is no longer an empty text block" do
      session = seed_session()
      accrete!(seed_request(session, body: turn_one("delegate")))

      types = Repo.all(from c in ContentBlock, select: c.block_type)

      assert "tool_use" in types

      refute Enum.any?(
               Repo.all(from c in ContentBlock, select: c.content),
               &(&1 =~ ~s("text":""))
             )
    end

    test "the tool answer carries the call id, so it can be paired at all" do
      session = seed_session()
      accrete!(seed_request(session, body: turn_two()))

      assert [result] = Repo.all(from c in ContentBlock, where: c.block_type == "tool_result")
      assert Jason.decode!(result.content)["tool_use_id"] == "call_delegate_1"
    end

    test "a spawned child nests under the call that briefed it, with nothing configured" do
      # `delegate` and `tasks[].objective` ship in the defaults (ADR-0113's
      # amendment), because Lemieux is a dependency of this project rather than
      # a client of it. An operator who had to remember a setting for a harness
      # the release already knows would discover the omission as "subagents do
      # not work".
      child = spawn_scene()

      assert child.kind == "subagent"
      assert child.spawning_tool_use_id == "call_delegate_1"
      assert child.spawn_confidence == "verified"
    end

    test "a spawn tool no shipped default names claims nothing" do
      # The property the settings still carry, on a verb this release has never
      # heard of: the call is recorded, paired and labelled, and it is not read
      # as lineage. One setting is the whole fix, and it is the operator's.
      child = spawn_scene(tool_name: "handoff")

      assert child.kind == "subagent"
      assert child.spawning_tool_use_id == nil
    end
  end

  describe "a Codex spawn_agent" do
    # Codex's `message` reaches the gateway encrypted, and the child opens on
    # its environment context rather than the brief, so no tier of evidence
    # can match. The call still ships as a spawn verb, links in order, and
    # titles its child by `task_name` without ever showing the ciphertext.
    @ciphertext String.duplicate("gAAAAABpQz9vX1Rq-encrypted_payload_", 4)

    test "links its child and titles it by task name, never by the ciphertext" do
      session = seed_session()

      accrete!(seed_request(session, body: codex_parent()))
      accrete!(seed_request(session, agent_id: "codex-child-thread", body: codex_child()))

      child = Repo.one!(from a in Agent, where: a.agent_key == "codex-child-thread")
      assert child.kind == "subagent"
      assert child.spawning_tool_use_id == "call_spawn_1"

      member = Enum.find(SessionAgents.roster(session), &(&1.id == child.id))
      assert member.title == "read_project_files"
      assert member.label == "read_project_files"
      assert member.goal == nil
    end
  end

  defp codex_parent do
    %{
      "model" => "gpt-6.1-sol",
      "messages" => [
        %{"role" => "user", "content" => "spawn a subagent to read files"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{
              "id" => "call_spawn_1",
              "type" => "function",
              "function" => %{
                "name" => "spawn_agent",
                "arguments" =>
                  Jason.encode!(%{"task_name" => "read_project_files", "message" => @ciphertext})
              }
            }
          ]
        },
        %{
          "role" => "tool",
          "tool_call_id" => "call_spawn_1",
          "content" => ~s({"task_name":"/root/read_project_files"})
        }
      ]
    }
  end

  defp codex_child do
    %{
      "model" => "gpt-6.1-sol",
      "messages" => [
        %{"role" => "user", "content" => "<environment_context>cwd</environment_context>"}
      ]
    }
  end

  # The parent's loop, then the child's own request — a harness that gives its
  # subagent its own agent id and replays the brief as the opening message,
  # which is what makes the verified tier reachable.
  defp spawn_scene(opts \\ []) do
    tool_name = Keyword.get(opts, :tool_name, "delegate")
    session = seed_session()

    accrete!(seed_request(session, body: turn_two(tool_name)))
    accrete!(seed_request(session, agent_id: "child-1", body: child_body()))

    Repo.one!(from a in Agent, where: a.agent_key == "child-1")
  end

  defp turn_one(tool_name) do
    %{
      "model" => "gpt-5.6",
      "tools" => [
        %{
          "type" => "function",
          "function" => %{
            "name" => tool_name,
            "description" => "Run one to three read-only investigations",
            "parameters" => %{"type" => "object", "properties" => %{}}
          }
        }
      ],
      "messages" => [
        %{"role" => "system", "content" => "You are Lemieux."},
        %{"role" => "user", "content" => "audit the gateway"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{
              "id" => "call_delegate_1",
              "type" => "function",
              "function" => %{
                "name" => tool_name,
                "arguments" => Jason.encode!(%{"tasks" => [%{"objective" => @brief}]})
              }
            }
          ]
        }
      ]
    }
  end

  # The next turn replays the whole history and appends the answer, the way an
  # agent harness does.
  defp turn_two(tool_name \\ "delegate") do
    body = turn_one(tool_name)

    answer = %{
      "role" => "tool",
      "tool_call_id" => "call_delegate_1",
      "content" => Jason.encode!(%{"status" => "ok", "child_id" => "child-1"})
    }

    Map.put(body, "messages", body["messages"] ++ [answer])
  end

  defp child_body do
    %{
      "model" => "gpt-5.6",
      "messages" => [%{"role" => "user", "content" => @brief}]
    }
  end

  defp accrete!(id) do
    request = Accretion.load_for_accretion(id)
    assert {:ok, _count} = Accretion.accrete(request, request.body)
    :ok
  end

  defp seed_session do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  defp seed_request(session_id, opts) do
    body = Keyword.fetch!(opts, :body)
    blocks = Blocks.walk(body)
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    {:ok, key, _token} = Keys.create_key(%{name: "chat-#{System.unique_integer([:positive])}"})

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "chat-tool-calls",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session_id),
        agent_id: Keyword.get(opts, :agent_id),
        resolved_model: "gpt-5.6",
        ingress_dialect: "openai_chat",
        status: "ok",
        requested_at: now,
        completed_at: now,
        total_input_tokens: 100,
        request_class: "main",
        class_method: "default",
        class_confidence: "medium",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "chat-tool-calls",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "chat-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])
    Store.put(id, blocks, true)

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(id),
        method: "POST",
        path: "/v1/chat/completions",
        request_body: Jason.encode!(body),
        chunk_timings: [],
        inserted_at: now
      }
    ])

    id
  end
end
