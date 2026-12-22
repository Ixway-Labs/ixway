defmodule Ixway.Observe.Extract.AuxiliaryTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys

  alias Ixway.Observe.{
    Accretion,
    Agent,
    Blocks,
    Classify,
    Derive,
    Message,
    RequestRecord,
    ToolCalls
  }

  alias Ixway.Observe.Blocks.{Sequence, Store}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallSelection,
    Detectors,
    Digest,
    Eligibility,
    Ephemeral,
    Insights,
    LabeledCall,
    LabeledTurn,
    SessionDigest,
    Worker
  }

  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    previous = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)

    on_exit(fn ->
      Application.put_env(:ixway, Extract, previous || [])
      SettingsCache.delete("extract.include_utility")
      SettingsCache.delete("extract.include_compaction")
    end)

    {:ok, key, _token} = Keys.create_key(%{name: "auxiliary-test"})
    %{key: key}
  end

  test "off preserves utility classification, overhead and absent analysis", %{key: key} do
    id = seed(key)
    derive(id)
    request = Repo.get!(RequestRecord, id)
    assert request.request_class == "utility"
    refute Accretion.load_for_accretion(id, body: :none).in_thread
    assert is_nil(Accretion.load_for_accretion(id, body: :none).accreted_at)
    assert Extract.eligible_count() == 0
    assert [%{activity: "overhead"}] = Insights.purpose_spend()
  end

  test "utility analysis labels the current work, its response and completed tool calls", %{
    key: key
  } do
    assert {:ok, _} = Settings.put("extract.include_utility", true)
    id = seed(key)
    derive(id)
    request = Repo.get!(RequestRecord, id)
    assert request.request_class == "utility"
    refute Accretion.load_for_accretion(id, body: :none).in_thread
    assert Repo.get!(Agent, request.derived_agent_id).kind == "utility"
    assert is_nil(request.thread_parent_id)
    assert Enum.count(Accretion.thread_rows(id)) == 3
    assert Eligibility.eligible_turn_ids() == [request.serving_turn_id]

    assert {:ok, messages} = Digest.load_turn(request.serving_turn_id)
    digest = Digest.build(messages)
    assert digest =~ "review the command safety"
    assert digest =~ "inspect the failing test"
    assert digest =~ "safe to execute"
    refute digest =~ "old unrelated task"
    assert [call] = CallSelection.selected_calls()
    assert_enqueued(worker: Worker, args: %{"turn_id" => request.serving_turn_id})
    assert_enqueued(worker: Worker, args: %{"tool_call_id" => call.id})
    assert :ok = perform(%{"turn_id" => request.serving_turn_id})
    assert :ok = perform(%{"tool_call_id" => call.id})
    assert Repo.aggregate(LabeledTurn, :count) == 1
    assert Repo.aggregate(LabeledCall, :count) == 1
    assert [%{activity: "fix"}] = Insights.purpose_spend()
    assert {:ok, session} = SessionDigest.load_session(request.derived_session_id)
    assert session.coverage.labeled == 1
    assert session.shape.requests == 1
    assert session.shape.utility == 1
    assert SessionDigest.build(session) =~ "1 utility analysis"
    assert {:ok, _} = Settings.put("extract.session_tier", false)
    refute Extract.session_tier?()
    assert {:ok, _} = Settings.put("extract.session_tier", true)
    on_exit(fn -> SettingsCache.delete("extract.session_tier") end)
    assert :ok = perform(%{"session_id" => request.derived_session_id})
    assert Repo.aggregate(Ixway.Observe.Extract.LabeledSession, :count) == 1
  end

  test "same content in two requests has isolated lanes and shares the label memo", %{key: key} do
    Settings.put("extract.include_utility", true)
    ids = [seed(key), seed(key)]
    Enum.each(ids, &derive/1)
    turns = for id <- ids, do: Repo.get!(RequestRecord, id).serving_turn_id
    Enum.each(turns, fn turn -> assert :ok = perform(%{"turn_id" => turn}) end)
    assert Repo.aggregate(Agent, :count) == 2
    assert Repo.aggregate(LabeledTurn, :count) == 2
    assert Repo.aggregate(Ixway.Observe.Extract.TurnInsight, :count) == 1
  end

  test "turning the option off refuses already queued auxiliary labels", %{key: key} do
    Settings.put("extract.include_utility", true)
    id = seed(key)
    derive(id)
    turn = Repo.get!(RequestRecord, id).serving_turn_id
    [call] = CallSelection.selected_calls()
    Settings.put("extract.include_utility", false)
    assert {:cancel, :class_excluded} = perform(%{"turn_id" => turn})
    assert {:cancel, :class_excluded} = perform(%{"tool_call_id" => call.id})
    assert Extract.eligible_count() == 0
    assert CallSelection.selected_calls() == []
  end

  test "compaction has independent consent and internal traffic always stays excluded", %{
    key: key
  } do
    Settings.put("extract.include_utility", true)
    compaction = seed(key, class: "compaction")
    derive(compaction)
    assert is_nil(Accretion.load_for_accretion(compaction, body: :none).accreted_at)
    Settings.put("extract.include_compaction", true)
    derive(compaction)

    assert Repo.get!(Agent, Repo.get!(RequestRecord, compaction).derived_agent_id).kind ==
             "compaction"

    for class <- Eligibility.self_traffic_classes() do
      id = seed(key, class: class)
      derive(id)
      assert is_nil(Accretion.load_for_accretion(id, body: :none).accreted_at)
      assert class in Eligibility.excluded_classes()
    end

    assert Extract.eligible_count() == 1
  end

  test "capture opt-out, interruptions and forgotten content cannot become labels", %{key: key} do
    Settings.put("extract.include_utility", true)

    for opts <- [[capture: false], [interrupted: true]] do
      id = seed(key, opts)
      derive(id)
      assert is_nil(Accretion.load_for_accretion(id, body: :none).accreted_at)
    end

    id = seed(key)
    derive(id)
    turn = Repo.get!(RequestRecord, id).serving_turn_id
    Repo.update_all(Ixway.Observe.ContentBlock, set: [content: nil])
    assert {:error, :content_unavailable} = Digest.load_turn(turn)
    assert {:cancel, :content_unavailable} = perform(%{"turn_id" => turn})
  end

  test "normal conversation cannot inherit an auxiliary analysis thread", %{key: key} do
    Settings.put("extract.include_utility", true)
    utility = seed(key)
    derive(utility)
    ordinary = seed(key, class: "main", in_thread: true)

    Repo.update_all(from(r in RequestRecord, where: r.id == ^ordinary),
      set: [
        prefix_parent_id: utility,
        derived_session_id: Repo.get!(RequestRecord, utility).derived_session_id
      ]
    )

    request = Accretion.load_for_accretion(ordinary)
    assert {:ok, _} = Accretion.accrete_stored(request, Sequence.input_blocks(ordinary))
    result = Repo.get!(RequestRecord, ordinary)
    assert is_nil(result.thread_parent_id)
    assert Repo.get!(Agent, result.derived_agent_id).kind == "main"
    assert result.derived_agent_id != Repo.get!(RequestRecord, utility).derived_agent_id

    assert Repo.aggregate(
             from(m in Message, where: m.agent_id == ^result.derived_agent_id),
             :count
           ) == 5
  end

  test "an auxiliary spawn snapshot cannot claim a real subagent", %{key: key} do
    Settings.put("extract.include_utility", true)
    id = seed(key, tool: "Agent")
    derive(id)
    request = Repo.get!(RequestRecord, id)
    child_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all(Agent, [
      %{
        id: child_id,
        session_id: request.derived_session_id,
        agent_key: "real-child",
        kind: "subagent",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    ToolCalls.link_spawns(request.derived_session_id)
    assert is_nil(Repo.get!(Agent, child_id).spawning_tool_use_id)
    assert Repo.aggregate(Ixway.Observe.Output, :count) == 0
  end

  test "a copied command result does not publish or re-anchor an output", %{key: key} do
    Settings.put("extract.include_utility", true)

    id =
      seed(key,
        tool: "Bash",
        tool_input: %{"command" => "git commit -m guard"},
        tool_result: "[main abc1234] guard"
      )

    derive(id)
    turn = Repo.get!(RequestRecord, id).serving_turn_id
    assert {:ok, messages} = Digest.load_turn(turn)
    assert [%{kind: "commit"}] = Detectors.detect(messages)
    assert Repo.aggregate(Ixway.Observe.Output, :count) == 0
  end

  defp perform(args), do: Worker.perform(%Oban.Job{args: Extract.automatic_args(args)})
  defp derive(id), do: assert(:ok = Derive.perform(%Oban.Job{args: %{"request_id" => id}}))

  test "ephemeral and stored auxiliary analysis share the same memo", %{key: key} do
    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend, ephemeral: true)
    assert {:ok, _} = Settings.put("extract.include_utility", true)
    id = seed(key)
    derive(id)
    request = Accretion.load_for_accretion(id)

    turn =
      Ephemeral.offer(request.body, %{class: :utility, in_thread?: false},
        completed?: true,
        input_blocks: Blocks.walk(request.body),
        response_blocks: Blocks.walk_response([%{"type" => "text", "text" => "safe to execute"}])
      )

    assert {:ok, messages} = Digest.load_turn(Repo.get!(RequestRecord, id).serving_turn_id)
    assert turn.digest == Digest.build(messages, Detectors.detect(messages))
    refute turn.digest =~ "old unrelated task"
    assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, id)
    assert :ok = perform(%{"turn_id" => Repo.get!(RequestRecord, id).serving_turn_id})

    assert length(Insights.session_path(Repo.get!(RequestRecord, id).derived_session_id).turns) ==
             1
  end

  test "a no-capture utility label appears alongside a stored conversation", %{key: key} do
    Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend, ephemeral: true)
    assert {:ok, _} = Settings.put("extract.include_utility", true)
    stored = seed(key, class: "main", in_thread: true)
    derive(stored)
    id = seed(key, capture: false)
    derive(id)
    body = %{"messages" => [%{"role" => "user", "content" => "review new utility work"}]}

    turn =
      Ephemeral.offer(body, %{class: :utility, in_thread?: false},
        completed?: true,
        input_blocks: Blocks.walk(body),
        response_blocks: Blocks.walk_response([%{"type" => "text", "text" => "reviewed"}])
      )

    assert :labeled = Ephemeral.label(Ixway.ExtractStubBackend, turn, id)
    path = Insights.session_path(Repo.get!(RequestRecord, id).derived_session_id)
    assert Enum.any?(path.turns, &(&1.agent_kind == "utility" and &1.turn_id == nil))
    assert Enum.any?(path.turns, &(&1.agent_kind == "main" and &1.turn_id != nil))
  end

  defp seed(key, opts \\ []) do
    id = Ecto.UUID.generate()

    body = %{
      "model" => "auxiliary-model",
      "max_tokens" => 64,
      "system" => "review the command safety",
      "messages" => [
        %{"role" => "user", "content" => "old unrelated task"},
        %{"role" => "assistant", "content" => "old answer"},
        %{"role" => "user", "content" => "inspect the failing test"},
        %{
          "role" => "assistant",
          "content" => [
            %{
              "type" => "tool_use",
              "id" => "read1",
              "name" => Keyword.get(opts, :tool, "Read"),
              "input" => Keyword.get(opts, :tool_input, %{"file_path" => "test.exs"})
            }
          ]
        },
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "tool_result",
              "tool_use_id" => "read1",
              "content" => Keyword.get(opts, :tool_result, "assert true")
            }
          ]
        }
      ]
    }

    verdict = Classify.classify(body, %{})
    assert verdict.class == :utility
    {blocks, count} = Blocks.walk_counted(body)

    now =
      DateTime.add(
        ~U[2026-08-03 20:00:00.000000Z],
        System.unique_integer([:positive]),
        :microsecond
      )

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "auxiliary-session",
        session_source: "client_header",
        resolved_model: "auxiliary-model",
        status: "ok",
        requested_at: now,
        total_input_tokens: 30,
        usage: %{"input_tokens" => 30, "output_tokens" => 5},
        request_class: opts[:class] || "utility",
        in_thread: opts[:in_thread] || false,
        unpriced: true,
        interrupted: opts[:interrupted] || false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "auxiliary-test",
        chain_seq: System.unique_integer([:positive]),
        row_hash: :crypto.hash(:sha256, id),
        hash_version: 1,
        inserted_at: now
      })

    Repo.insert_all("gateway_requests", [row])

    Store.put_batch(
      [
        {id, blocks, true, :input,
         %{key_id: row.virtual_key_id, requested_at: now, message_count: count}},
        {id, Blocks.walk_response([%{"type" => "text", "text" => "safe to execute"}]), true,
         :output, %{key_id: row.virtual_key_id, requested_at: now}}
      ],
      fresh: true
    )

    if Keyword.get(opts, :capture, true) do
      Repo.insert_all("raw_captures", [
        %{
          id: Ecto.UUID.bingenerate(),
          gateway_request_id: row.id,
          method: "POST",
          path: "/v1/messages",
          request_body: Jason.encode!(body),
          chunk_timings: [],
          inserted_at: now
        }
      ])
    end

    id
  end
end
