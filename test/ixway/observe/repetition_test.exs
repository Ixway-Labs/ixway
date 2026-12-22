defmodule Ixway.Observe.RepetitionTest do
  @moduledoc """
  Duplicated work, and the two ways of counting it that disagree.

  The scenes here are the ones that decide whether this module accuses a
  harness of looping or reports what it actually did. Against the corpus this
  was built on, session scope called 18.5% of tool calls repeats and agent
  scope called none of them repeats — the difference was subagent fan-out
  throughout. So the fan-out scene is not a nice-to-have case: it is the one
  that has to come out `loops: 0`, or the detector is wrong in the direction
  that costs an operator trust.

  The second discriminator is context. An agent that asks again *after the
  answer has left its prompt* is recovering, not looping, and the test for
  that is the prefix graph rather than a compaction label —
  `Ixway.Observe.Classify` detects compaction by phrase and says outright that
  the reference corpus cannot validate it.

  `async: false` for the reason the other corpus modules carry it: blocks are
  content-addressed, so concurrent seeds of identical bodies contend on the
  same `content_blocks` primary keys and deadlock.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{Accretion, Blocks, Repetition}
  alias Ixway.Observe.Blocks.Store

  @model "repetition-test-model"
  @body "the contents of a.ex, which did not change between reads"

  describe "loops" do
    test "an agent that asks again with the answer still in front of it" do
      session = seed_session()

      accrete!(seed_request(session, body: turn(1)))
      accrete!(seed_request(session, body: turn(2)))

      report = report()

      assert report.loops.calls == 1
      assert report.loops.sessions == 1
      assert report.loops.bytes > 0
      # Nobody fanned out: one agent made both calls.
      assert report.fan_out.calls == 0
    end

    test "the duplicated answer is counted again for every turn that replays it" do
      session = seed_session()

      accrete!(seed_request(session, body: turn(1)))
      accrete!(seed_request(session, body: turn(2)))
      accrete!(seed_request(session, body: turn(2, trailing: "and again")))

      report = report()

      assert report.loops.calls == 1
      # The second read's own result block, re-sent as prompt input by the
      # turn after it. This is the cost that compounds and the one a
      # per-call count misses entirely.
      assert report.loops.resent >= 1
      assert report.loops.resent_bytes > 0
    end

    # ADR-0146: a turn stores only what its base did not supply, so the third
    # request's copy of the duplicated answer is inherited, not stored. The
    # count is of sends, and must not notice where a send is stored.
    test "a resend inherited from an earlier turn is counted like one stored with it" do
      session = seed_session()
      whole = scene(session, [])
      whole_report = report()

      assert own_input_rows(List.last(whole)) ==
               length(Blocks.walk(turn(2, trailing: "and again")))

      Repo.delete_all("gateway_requests")
      Repo.delete_all("messages")

      session = seed_session()

      {:ok, key, _token} =
        Keys.create_key(%{name: "repetition-shared-#{System.unique_integer([:positive])}"})

      suffix = scene(session, key: key, fresh: true)
      suffix_report = report()

      [_first, _second, third] = suffix
      assert own_input_rows(third) < length(Blocks.walk(turn(2, trailing: "and again")))

      assert suffix_report.loops.resent == whole_report.loops.resent
      assert suffix_report.loops.resent_bytes == whole_report.loops.resent_bytes
      assert suffix_report.loops.resent > 1
    end

    test "asking again after the answer left the prompt is recovery, not a loop" do
      session = seed_session()

      accrete!(seed_request(session, body: turn(1)))
      accrete!(seed_request(session, body: compacted_turn()))

      report = report()

      # The same call, the same answer, the same agent — and the first answer
      # is not in the second request's prompt, so the agent had genuinely lost
      # it. Counting this would tell an operator to fix a harness that behaved
      # correctly.
      assert report.loops.calls == 0
    end

    test "a different argument is different work" do
      session = seed_session()

      accrete!(seed_request(session, body: turn(1)))
      accrete!(seed_request(session, body: turn(2, path: "b.ex")))

      assert report().loops.calls == 0
    end
  end

  test "call evidence matches the later-call scope and carries drill identities" do
    session = seed_session()
    first = seed_request(session, body: turn(1))
    accrete!(first)
    second = seed_request(session, body: turn(2))
    accrete!(second)

    assert [%{session_id: ^session, request_id: ^second, id: call_id, tool: "read"}] =
             report().examples.loops

    assert is_binary(call_id)
    assert report().examples.fan_out == []
    future = DateTime.add(DateTime.utc_now(), 3_600, :second)
    assert Repetition.report(future, DateTime.add(future, 3_600, :second)).examples.loops == []
  end

  describe "fan-out" do
    test "siblings reading the same file are not a loop" do
      session = seed_session()

      accrete!(seed_request(session, agent_id: "child-1", body: turn(1)))
      accrete!(seed_request(session, agent_id: "child-2", body: turn(1)))

      report = report()

      # The finding that matters: no agent repeated itself, and the session
      # still paid twice.
      assert report.loops.calls == 0
      assert report.fan_out.calls == 1
      assert report.fan_out.sessions == 1
      assert report.signatures == 1
      assert report.max_agents == 2
    end

    test "one agent doing its own work is neither" do
      session = seed_session()

      accrete!(seed_request(session, agent_id: "child-1", body: turn(1)))
      accrete!(seed_request(session, agent_id: "child-2", body: turn(1, path: "b.ex")))

      report = report()

      assert report.loops.calls == 0
      assert report.fan_out.calls == 0
      assert report.signatures == 0
      assert report.max_agents == 0
    end

    test "the same call in two different sessions is two sessions doing it once" do
      accrete!(seed_request(seed_session(), body: turn(1)))
      accrete!(seed_request(seed_session(), body: turn(1)))

      report = report()

      assert report.loops.calls == 0
      assert report.fan_out.calls == 0
    end
  end

  describe "an empty window" do
    test "reports zeroes rather than nils" do
      report = report()

      assert report.loops.calls == 0
      assert report.loops.tokens == 0
      assert report.fan_out.resent == 0
      assert report.max_agents == 0
    end
  end

  ## Scenes

  # `n` turns of a conversation in which the agent reads the same path every
  # time, under a fresh call id — which is exactly the shape that gives two
  # identical calls two different block hashes.
  defp turn(n, opts \\ []) do
    path = Keyword.get(opts, :path, "a.ex")
    trailing = Keyword.get(opts, :trailing)

    messages =
      Enum.flat_map(1..n, fn i ->
        [
          %{
            "role" => "assistant",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "call_#{i}",
                "name" => "read",
                # Only the last call varies: an earlier turn is the read that
                # a later one either repeats or does not.
                "input" => %{"path" => if(i == n, do: path, else: "a.ex")}
              }
            ]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "call_#{i}", "content" => @body}
            ]
          }
        ]
      end)

    tail = if trailing, do: [%{"role" => "user", "content" => trailing}], else: []

    %{
      "model" => @model,
      "messages" => [%{"role" => "user", "content" => "read a.ex"}] ++ messages ++ tail
    }
  end

  # Turn two with the first read's answer gone from the prompt — what a
  # compaction, a context-window trim or a summarizing harness leaves behind.
  defp compacted_turn do
    %{
      "model" => @model,
      "messages" => [
        %{"role" => "user", "content" => "read a.ex"},
        %{
          "role" => "assistant",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => "call_2",
              "name" => "read",
              "input" => %{"path" => "a.ex"}
            }
          ]
        },
        %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => "call_2", "content" => @body}]
        }
      ]
    }
  end

  defp scene(session, opts) do
    for body <- [turn(1), turn(2), turn(2, trailing: "and again")] do
      id = seed_request(session, [body: body] ++ opts)
      accrete!(id)
      id
    end
  end

  defp own_input_rows(id) do
    Repo.aggregate(
      from(r in "request_blocks",
        where: r.gateway_request_id == type(^id, :binary_id) and r.direction == "input"
      ),
      :count
    )
  end

  defp report do
    now = DateTime.utc_now()
    Repetition.report(DateTime.add(now, -3600, :second), now)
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

    key =
      Keyword.get_lazy(opts, :key, fn ->
        {:ok, key, _token} =
          Keys.create_key(%{name: "repetition-#{System.unique_integer([:positive])}"})

        key
      end)

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "repetition",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session_id),
        agent_id: Keyword.get(opts, :agent_id),
        resolved_model: @model,
        ingress_dialect: "anthropic",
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
        chain_id: "repetition",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "repetition-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])

    # `fresh: true` stores the request the way the writer does, as a suffix
    # over an earlier one on its key where it can (ADR-0146); `put/4` is a
    # re-walk, and stores it whole.
    if opts[:fresh],
      do: Store.put_batch([{id, blocks, true, :input}], fresh: true),
      else: Store.put(id, blocks, true)

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(id),
        method: "POST",
        path: "/v1/messages",
        request_body: Jason.encode!(body),
        chunk_timings: [],
        inserted_at: now
      }
    ])

    id
  end
end
