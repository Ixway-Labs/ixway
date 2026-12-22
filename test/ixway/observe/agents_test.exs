defmodule Ixway.Observe.AgentsTest do
  @moduledoc """
  The asserted agent graph (ADR-0113): the parent edge a client offers to state,
  and which actor that makes the root.

  The regression guard is the first test here, not the last. `x-ixway-parent-agent-id`
  was stored and read by nothing, and the obvious fix — "an agent asserting no
  parent is the root" — would have re-filed every subagent in the reference
  corpus as a main loop, because Claude Code labels its children and never its
  root. So the rule that ships keeps today's answer for that harness and
  corrects the *other* one from the session's edge set.
  """

  # The accretion fixtures publish gateway keys, taking the organization-wide
  # authority lock and writing the shared key cache. Sandbox rollback does not
  # isolate those resources from concurrent cases.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, Agent, Agents, Blocks}
  alias Ixway.Observe.Blocks.Store

  describe "the shape Claude Code sends" do
    @tag :regression
    test "an asserted key with no parent anywhere stays a subagent" do
      session = seed_session()
      _main = seed_agent(session, key: nil, kind: "main")
      child = seed_agent(session, key: "agent-sub-1", kind: "subagent")

      :ok = Agents.reconcile(session)

      assert %{kind: "subagent", parent_agent_key: nil, parent_agent_id: nil} =
               Repo.get!(Agent, child)
    end
  end

  describe "a harness that labels every actor" do
    test "the agent others claim as parent is promoted to the root" do
      session = seed_session()
      root = seed_agent(session, key: "root-1", kind: "subagent")
      child = seed_agent(session, key: "child-1", kind: "subagent", parent: "root-1")

      :ok = Agents.reconcile(session)

      assert %{kind: "main"} = Repo.get!(Agent, root)
      assert %{kind: "subagent", parent_agent_id: ^root} = Repo.get!(Agent, child)
    end

    test "a child is never promoted, however many grandchildren claim it" do
      session = seed_session()
      _root = seed_agent(session, key: "root-1", kind: "subagent")
      middle = seed_agent(session, key: "mid-1", kind: "subagent", parent: "root-1")
      _leaf = seed_agent(session, key: "leaf-1", kind: "subagent", parent: "mid-1")

      :ok = Agents.reconcile(session)

      assert %{kind: "subagent"} = Repo.get!(Agent, middle)
    end

    test "an agent naming itself as its parent does not promote itself" do
      session = seed_session()
      self_parent = seed_agent(session, key: "loop-1", kind: "subagent", parent: "loop-1")

      :ok = Agents.reconcile(session)

      assert %{kind: "subagent", parent_agent_id: nil} = Repo.get!(Agent, self_parent)
    end

    test "reconciling twice changes nothing" do
      session = seed_session()
      root = seed_agent(session, key: "root-1", kind: "subagent")
      child = seed_agent(session, key: "child-1", kind: "subagent", parent: "root-1")

      :ok = Agents.reconcile(session)
      before = Enum.map([root, child], &Repo.get!(Agent, &1))
      :ok = Agents.reconcile(session)

      assert Enum.map([root, child], &Repo.get!(Agent, &1)) == before
    end
  end

  describe "an assertion that resolves to nothing" do
    test "keeps the key, leaves the id null, and is reported as coverage" do
      session = seed_session()
      child = seed_agent(session, key: "child-1", kind: "subagent", parent: "never-seen")

      :ok = Agents.reconcile(session)

      assert %{parent_agent_key: "never-seen", parent_agent_id: nil} = Repo.get!(Agent, child)
      assert Enum.any?(Agents.graph_findings(nil), &(&1 =~ "assert a parent that never sent"))
    end

    test "a session with two roots is reported, because kind is then ambiguous" do
      session = seed_session()
      seed_agent(session, key: nil, kind: "main")
      seed_agent(session, key: "root-1", kind: "main")

      assert Enum.any?(Agents.graph_findings(nil), &(&1 =~ "more than one main agent"))
    end

    test "nothing to say about a session with one root" do
      session = seed_session()
      seed_agent(session, key: nil, kind: "main")

      assert Agents.graph_findings(nil) == []
    end
  end

  describe "through accretion, from the headers the client sent" do
    test "later requests keep the persisted agent and its first non-null parent assertion" do
      session = seed_session()

      for key <- [nil, "labelled"] do
        requests =
          for parent <- [nil, "first", "conflicting", nil] do
            id =
              seed_request(session,
                agent_id: key,
                parent_agent_id: parent,
                body: chat_body("turn")
              )

            request = Accretion.load_for_accretion(id)
            assert {:ok, _} = Accretion.accrete(request, request.body)

            Repo.one!(
              from r in "gateway_requests",
                where: r.id == ^Ecto.UUID.dump!(id),
                select: type(r.derived_agent_id, Ecto.UUID)
            )
          end

        assert [agent_id] = Enum.uniq(requests)
        assert %{agent_key: ^key, parent_agent_key: "first"} = Repo.get!(Agent, agent_id)
      end

      assert Repo.aggregate(from(a in Agent, where: a.session_id == ^session), :count) == 2
    end

    test "a Chat body on a parent-asserting request nests under the parent it names" do
      session = seed_session()

      parent_request =
        seed_request(session, agent_id: "agent-parent", body: chat_body("plan the work"))

      child_request =
        seed_request(session,
          agent_id: "agent-child",
          parent_agent_id: "agent-parent",
          body: chat_body("inspect the router")
        )

      for id <- [parent_request, child_request] do
        request = Accretion.load_for_accretion(id)
        assert {:ok, _count} = Accretion.accrete(request, request.body)
      end

      agents = Repo.all(from a in Agent, where: a.session_id == ^session, order_by: a.agent_key)

      assert [child, parent] = agents
      assert parent.agent_key == "agent-parent"
      assert child.agent_key == "agent-child"

      # The parent is claimed, so it is the root — and the child points at it
      # by id, not merely by the string the client asserted.
      assert parent.kind == "main"
      assert child.kind == "subagent"
      assert child.parent_agent_key == "agent-parent"
      assert child.parent_agent_id == parent.id
    end
  end

  defp chat_body(text) do
    %{
      "model" => "gpt-5.6",
      "messages" => [%{"role" => "user", "content" => text}]
    }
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

  defp seed_agent(session_id, opts) do
    now = DateTime.utc_now()
    id = Ecto.UUID.generate()

    Repo.insert_all(Agent, [
      %{
        id: id,
        session_id: session_id,
        agent_key: Keyword.get(opts, :key),
        kind: Keyword.fetch!(opts, :kind),
        parent_agent_key: Keyword.get(opts, :parent),
        first_seen_at: now,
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

    {:ok, key, _token} = Keys.create_key(%{name: "agents-#{System.unique_integer([:positive])}"})

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "agents-test",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session_id),
        agent_id: Keyword.get(opts, :agent_id),
        parent_agent_id: Keyword.get(opts, :parent_agent_id),
        resolved_model: "gpt-5.6",
        ingress_dialect: "openai_chat",
        status: "ok",
        requested_at: now,
        completed_at: now,
        total_input_tokens: 10,
        request_class: "subagent",
        class_method: "asserted_agent",
        class_confidence: "exact",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "agents-test",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "agents-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])
    Store.put(id, blocks, false)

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
