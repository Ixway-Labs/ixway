defmodule Ixway.Observe.ResponsesAccretionTest do
  @moduledoc """
  A Codex `/v1/responses` request accretes into a thread (ADR-0075).

  The defect these cover is the sibling of ADR-0036's, one dialect over.
  `Accretion.thread_messages/1` read `body["messages"]`; a Responses body
  states `input` and nothing else, so it yielded `[]`. That was invisible
  only because `Classify.structural/1` filed the same bodies
  `{:utility, :probe}` and `accretable?/1` refused them — the two defects
  masked each other, and fixing either one alone is what makes the *other*
  destructive: an in-thread request whose body reads as no messages is
  marked accreted over an empty thread, permanently, because `accretable?/1`
  requires a nil `accreted_at`. That is the shape that stranded 4,492
  requests and their spend on an early deployment.

  These seed blocks the way settlement does rather than calling accretion
  alone, for the reason `CompletionsAccretionTest` gives:
  `message_blocks.block_hash` references `content_blocks(hash)`, so
  reconstruction is legal only if `Blocks.walk/1` wrote those exact rows from
  the same body. A test that stubbed the block store would pass while
  production hit a foreign key violation — which is precisely the risk of
  teaching a second reader its own idea of what a Responses body's thread is.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys

  alias Ixway.Observe.{
    Accretion,
    Blocks,
    ContentBlock,
    Message,
    NestedToolCall,
    Output,
    Replay,
    ToolCall,
    ToolCalls
  }

  alias Ixway.Observe.Blocks.{Sequence, Store}

  @fixture "test/support/fixtures/codex_wire/codex_turn2_request.json"

  test "completed custom and function output joins replayed history to one paired call" do
    previous = Application.fetch_env(:ixway, Ixway.Observe.Extract)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Observe.Extract, value)
        :error -> Application.delete_env(:ixway, Ixway.Observe.Extract)
      end
    end)

    Application.put_env(:ixway, Ixway.Observe.Extract,
      backend: Ixway.ExtractStubBackend,
      call_policy: "all",
      call_min_bytes: 0
    )

    for {type, input_key, input} <- [
          {"custom_tool_call", "input", "text(await tools.read());"},
          {"function_call", "arguments", ~s({"path":"sample.txt"})}
        ] do
      user = %{"type" => "message", "role" => "user", "content" => "Read the sample"}

      call = %{
        "type" => type,
        "id" => "item-1",
        "call_id" => "call-1",
        "name" => "exec",
        input_key => input,
        "status" => "completed"
      }

      source = seed(%{"input" => [user]})

      events = [
        %{"type" => "response.output_item.done", "output_index" => 0, "item" => call},
        %{
          "type" => "response.completed",
          "response" => %{"status" => "completed", "output" => []}
        }
      ]

      bytes = Enum.map_join(events, &"data: #{Jason.encode!(&1)}\n\n")
      assert {:ok, replay} = Replay.response(bytes, :responses)
      Store.put(source, Blocks.walk_response(replay.blocks), true, :output)

      result = %{
        "type" => type <> "_output",
        "id" => "result-item",
        "call_id" => "call-1",
        "output" => "sample contents"
      }

      carrier = seed(%{"input" => [user, Map.drop(call, ["id", "status"]), result]}, source)
      request = Accretion.load_for_accretion(carrier)
      assert {:ok, _} = Accretion.accrete(request, request.body)

      assert [
               %{
                 tool_name: "exec",
                 tool_use_id: "call-1",
                 issued_request_id: ^source,
                 result_request_id: ^carrier,
                 resolved: true
               }
             ] = ToolCalls.for_session(request.derived_session_id)

      paired = Repo.one!(from t in ToolCall, where: t.session_id == ^request.derived_session_id)
      assert paired.use_message_id && paired.result_message_id
      assert_enqueued(worker: Ixway.Observe.Extract.Worker, args: %{"tool_call_id" => paired.id})
      assert paired.use_block_hash == hd(Blocks.walk_response(replay.blocks)).hash
      assert Enum.map(thread(carrier), & &1.turn_boundary) == [true, false, false]

      assert :skip =
               carrier |> Accretion.load_for_accretion() |> then(&Accretion.accrete(&1, &1.body))

      assert Repo.aggregate(
               from(t in ToolCall, where: t.session_id == ^request.derived_session_id),
               :count
             ) == 1
    end
  end

  test "a call accreted without stored content keeps its error state and operation digest" do
    # `seed/2` stores no block content, so these calls are paired from the
    # metadata settlement kept beside each block identity (ADR-0278), and
    # deleting the capture leaves nothing else to read them from.
    user = %{"type" => "message", "role" => "user", "content" => "Import the data"}
    program = "const r = await tools.exec_command({cmd: \"make import\"});\ntext(r.output);\n"

    items =
      for {output, n} <- [
            {"Chunk ID: a\nWall time: 0.1 seconds\nProcess exited with code 2\nOutput:\nfail\n",
             1},
            {"Chunk ID: a\nWall time: 0.1 seconds\nProcess exited with code 2\nOutput:\nfail\n",
             2},
            {"sample contents", 3}
          ],
          item <- [
            %{
              "type" => "custom_tool_call",
              "call_id" => "call-#{n}",
              "name" => "exec",
              "input" => program
            },
            %{"type" => "custom_tool_call_output", "call_id" => "call-#{n}", "output" => output}
          ],
          do: item

    body = %{"input" => [user | items]}

    # The capture path and the capture-free path must read the same calls.
    captured = seed(body)
    request = Accretion.load_for_accretion(captured)
    assert {:ok, _} = Accretion.accrete(request, request.body)
    with_capture = calls(request.derived_session_id)

    bare = seed(body)

    Repo.delete_all(
      from c in "raw_captures", where: c.gateway_request_id == ^Ecto.UUID.dump!(bare)
    )

    request = Accretion.load_for_accretion(bare)
    assert is_nil(request.raw_body)
    assert {:ok, _} = Accretion.accrete_stored(request, Sequence.input_blocks(bare))

    assert calls(request.derived_session_id) == with_capture

    assert [
             {"call-1", true, digest, failed},
             {"call-2", true, digest, failed},
             {"call-3", nil, digest, other}
           ] = with_capture

    assert digest == ToolCalls.input_sha256(%{"input" => program})
    assert is_binary(failed) and is_binary(other) and failed != other
  end

  describe "MCP calls" do
    test "an Anthropic mcp_tool_use and its mcp_tool_result pair under the qualified name" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => "echo it"},
          %{
            "role" => "assistant",
            "content" => [
              %{
                "type" => "mcp_tool_use",
                "id" => "mcptoolu_1",
                "name" => "echo",
                "server_name" => "example-mcp",
                "input" => %{"message" => "hi"}
              },
              %{
                "type" => "mcp_tool_result",
                "tool_use_id" => "mcptoolu_1",
                "is_error" => true,
                "content" => [%{"type" => "text", "text" => "boom"}]
              }
            ]
          }
        ]
      }

      [row] = accrete_both_ways(body)
      assert row.tool_name == "mcp__example-mcp__echo"
      assert row.is_error == true
      assert row.use_message_id and row.result_message_id
      assert row.input_sha256 == ToolCalls.input_sha256(%{"input" => %{"message" => "hi"}})
      assert row.use_block_type == "mcp_tool_use"
    end

    test "an OpenAI mcp_call is one row with both halves anchored on its block" do
      user = %{"type" => "message", "role" => "user", "content" => "ask"}

      call = %{
        "type" => "mcp_call",
        "id" => "mcp_1",
        "server_label" => "deepwiki",
        "name" => "ask",
        "arguments" => ~s({"q":"x"}),
        "output" => "answer",
        "error" => nil
      }

      pending = %{call | "id" => "mcp_2", "output" => nil}
      failed = %{call | "id" => "mcp_3", "output" => nil, "error" => %{"message" => "no"}}

      rows = accrete_both_ways(%{"input" => [user, call, pending, failed]})

      assert [{"mcp_1", false, true}, {"mcp_2", nil, false}, {"mcp_3", true, true}] =
               Enum.map(rows, &{&1.tool_use_id, &1.is_error, not is_nil(&1.result_block_hash)})

      assert Enum.all?(rows, &(&1.tool_name == "mcp__deepwiki__ask"))
      assert Enum.all?(rows, &(&1.use_block_type == "mcp_call"))
      [one | _] = rows
      assert one.use_block_hash == one.result_block_hash
      assert one.input_sha256 == ToolCalls.input_sha256(%{"input" => %{"q" => "x"}})
    end

    test "a Codex MCP call keeps its server in the stored name" do
      user = %{"type" => "message", "role" => "user", "content" => "go"}

      items = [
        %{
          "type" => "function_call",
          "call_id" => "c1",
          "namespace" => "mcp__github__",
          "name" => "create_issue",
          "arguments" => "{}"
        },
        %{"type" => "function_call_output", "call_id" => "c1", "output" => "done"}
      ]

      assert [%{tool_name: "mcp__github__create_issue", result_block_hash: hash}] =
               accrete_both_ways(%{"input" => [user | items]})

      assert is_binary(hash)
    end

    # Accretes once from the capture and once from stored metadata alone (no
    # retained content, no capture), asserting both read the same rows.
    defp accrete_both_ways(body) do
      captured = seed(body)
      request = Accretion.load_for_accretion(captured)
      assert {:ok, _} = Accretion.accrete(request, request.body)
      with_capture = mcp_rows(request.derived_session_id)

      bare = seed(body)

      Repo.delete_all(
        from c in "raw_captures", where: c.gateway_request_id == ^Ecto.UUID.dump!(bare)
      )

      request = Accretion.load_for_accretion(bare)
      assert {:ok, _} = Accretion.accrete_stored(request, Sequence.input_blocks(bare))
      assert mcp_rows(request.derived_session_id) == with_capture
      with_capture
    end

    defp mcp_rows(session_id) do
      Repo.all(
        from t in ToolCall,
          left_join: c in ContentBlock,
          on: c.hash == t.use_block_hash,
          where: t.session_id == ^session_id,
          order_by: t.tool_use_id,
          select: %{
            tool_use_id: t.tool_use_id,
            tool_name: t.tool_name,
            is_error: t.is_error,
            input_sha256: t.input_sha256,
            use_message_id: t.use_message_id,
            result_message_id: t.result_message_id,
            use_block_hash: t.use_block_hash,
            result_block_hash: t.result_block_hash,
            use_block_type: c.block_type
          }
      )
      # Message ids are per session; whether a half exists is what must agree.
      |> Enum.map(fn row ->
        %{
          row
          | use_message_id: not is_nil(row.use_message_id),
            result_message_id: not is_nil(row.result_message_id)
        }
      end)
    end
  end

  describe "hosted web search" do
    test "Codex web_search_call items are provider calls named web_search, from capture or metadata" do
      user = %{"type" => "message", "role" => "user", "content" => "search"}
      action = %{"type" => "open_page", "url" => "https://docs.example.com/x?q=secret"}

      done = %{
        "type" => "web_search_call",
        "id" => "ws_1",
        "status" => "completed",
        "action" => action
      }

      failed = %{done | "id" => "ws_2", "status" => "failed"}
      running = %{done | "id" => "ws_3", "status" => "in_progress"}

      rows = accrete_both_ways(%{"input" => [user, done, failed, running]})

      assert [{"ws_1", false, true}, {"ws_2", true, true}, {"ws_3", nil, false}] =
               Enum.map(rows, &{&1.tool_use_id, &1.is_error, not is_nil(&1.result_block_hash)})

      assert Enum.all?(
               rows,
               &(&1.tool_name == "web_search" and &1.use_block_type == "web_search_call")
             )

      [one | _] = rows

      network =
        Repo.one!(
          from c in ContentBlock, where: c.hash == ^one.use_block_hash, select: c.tool_network
        )

      assert %{
               "targets" => [
                 %{
                   "host" => "docs.example.com",
                   "executed_by" => "provider",
                   "category" => "web_fetch"
                 }
               ]
             } =
               network

      refute Jason.encode!(network) =~ "secret"
    end
  end

  defp calls(session_id) do
    Repo.all(
      from t in ToolCall,
        where: t.session_id == ^session_id,
        order_by: t.tool_use_id,
        select: {t.tool_use_id, t.is_error, t.input_sha256, t.result_sha256}
    )
  end

  describe "code-mode programs (ADR-0285)" do
    @refresh ~s|const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py"});\ntext(JSON.stringify(r));\n|
    @rates ~s|const q = await tools.mcp__ops_records__query_carrier_rates({lane: "SEA-LAX"});\ntext(JSON.stringify(q));\n|
    @quiet ~s|const r = await tools.exec_command({cmd:"python3 scripts/refresh_rates.py"});\ntext(r.output);\n|

    defp script(body),
      do: [
        %{"type" => "input_text", "text" => "Script completed\nWall time 0.1 seconds\nOutput:\n"},
        %{"type" => "input_text", "text" => body}
      ]

    defp program_body do
      user = %{"type" => "message", "role" => "user", "content" => "Refresh the rates"}

      items =
        for {program, output, n} <- [
              {@refresh, script(~s|{"chunk_id":"a","exit_code":2,"output":"Traceback"}|), 1},
              {@rates, script(~s|{"content":[],"isError":false}|), 2},
              {@quiet, script("Traceback (most recent call last)\n"), 3}
            ],
            item <- [
              %{
                "type" => "custom_tool_call",
                "call_id" => "call-#{n}",
                "name" => "exec",
                "input" => program
              },
              %{"type" => "custom_tool_call_output", "call_id" => "call-#{n}", "output" => output}
            ],
            do: item

      %{"input" => [user | items]}
    end

    defp program_rows(session_id) do
      Repo.all(
        from t in ToolCall,
          left_join: n in NestedToolCall,
          on: n.tool_call_id == t.id,
          where: t.session_id == ^session_id,
          order_by: [t.tool_use_id, n.ordinal],
          select:
            {t.tool_use_id, t.tool_name, t.is_error, n.tool_name, n.input_sha256, n.is_error}
      )
    end

    test "each stated call becomes a nested row, attributed only where the output says which" do
      captured = seed(program_body())
      request = Accretion.load_for_accretion(captured)
      assert {:ok, _} = Accretion.accrete(request, request.body)
      with_capture = program_rows(request.derived_session_id)

      refresh =
        ToolCalls.input_sha256(%{"input" => %{"cmd" => "python3 scripts/refresh_rates.py"}})

      rates = ToolCalls.input_sha256(%{"input" => %{"lane" => "SEA-LAX"}})

      assert with_capture == [
               {"call-1", "exec", true, "exec_command", refresh, true},
               {"call-2", "exec", false, "mcp__ops_records__query_carrier_rates", rates, false},
               # The program printed only the command's output: unknown, not success.
               {"call-3", "exec", nil, "exec_command", refresh, nil}
             ]

      # Neither content nor capture, then content without capture: the metadata
      # settlement keeps beside each block answers the same rows (ADR-0278).
      for store_content? <- [false, true] do
        id = seed(program_body(), nil, store_content?)

        Repo.delete_all(
          from c in "raw_captures", where: c.gateway_request_id == ^Ecto.UUID.dump!(id)
        )

        request = Accretion.load_for_accretion(id)
        assert {:ok, _} = Accretion.accrete_stored(request, Sequence.input_blocks(id))
        assert program_rows(request.derived_session_id) == with_capture
      end
    end

    test "either half may arrive first" do
      user = %{"type" => "message", "role" => "user", "content" => "Refresh the rates"}

      call = %{
        "type" => "custom_tool_call",
        "call_id" => "call-1",
        "name" => "exec",
        "input" => @refresh
      }

      output = %{
        "type" => "custom_tool_call_output",
        "call_id" => "call-1",
        "output" => script(~s|{"exit_code":1}|)
      }

      first = seed(%{"input" => [user, call]})
      request = Accretion.load_for_accretion(first)
      assert {:ok, _} = Accretion.accrete(request, request.body)

      assert [{"call-1", "exec", nil, "exec_command", _sha, nil}] =
               program_rows(request.derived_session_id)

      second = seed(%{"input" => [user, call, output]}, first)
      request = Accretion.load_for_accretion(second)
      assert {:ok, _} = Accretion.accrete(request, request.body)

      assert [{"call-1", "exec", true, "exec_command", _sha, true}] =
               program_rows(request.derived_session_id)
    end
  end

  test "a direct exec_command commit and PR become outputs" do
    user = %{"type" => "message", "role" => "user", "content" => "Ship it"}
    header = "Chunk ID: a\nWall time: 0.4 seconds\nProcess exited with code 0\nOutput:\n"

    items =
      for {id, cmd, output} <- [
            {"call-1", "git commit -m ship", "[main 51de832] ship\n 1 file changed\n"},
            {"call-2", "gh pr create --fill", "https://github.com/example/repo/pull/7\n"}
          ],
          item <- [
            %{
              "type" => "function_call",
              "call_id" => id,
              "name" => "exec_command",
              "arguments" => Jason.encode!(%{"cmd" => cmd})
            },
            %{"type" => "function_call_output", "call_id" => id, "output" => header <> output}
          ],
          do: item

    id = seed(%{"input" => [user | items]}, nil, true)
    request = Accretion.load_for_accretion(id)
    assert {:ok, _} = Accretion.accrete(request, request.body)

    assert [
             {"commit", "51de832", "exact"},
             {"pull_request", "https://github.com/example/repo/pull/7", "exact"}
           ] =
             Repo.all(
               from o in Output,
                 where: o.session_id == ^request.derived_session_id,
                 order_by: o.kind,
                 select: {o.kind, o.locator, o.confidence}
             )
  end

  test "a code-mode program's one command becomes outputs only where its result names them" do
    # The captured code-mode call and output shapes above, with only the
    # command text changed: a printed result object, and two programs that
    # print only `r.output`.
    user = %{"type" => "message", "role" => "user", "content" => "Ship it"}

    items =
      for {id, cmd, print, body} <- [
            {"call-1", "git commit -m ship", "JSON.stringify(r)",
             ~s|{"chunk_id":"a","exit_code":0,"output":"[main 51de832] ship\\n"}|},
            {"call-2", "git commit -m again", "r.output", "nothing to commit\n"},
            {"call-3", "gh pr create --fill", "r.output",
             "https://github.com/example/repo/pull/7\n"}
          ],
          item <- [
            %{
              "type" => "custom_tool_call",
              "call_id" => id,
              "name" => "exec",
              "input" =>
                ~s|const r = await tools.exec_command({cmd:"#{cmd}"});\ntext(#{print});\n|
            },
            %{"type" => "custom_tool_call_output", "call_id" => id, "output" => script(body)}
          ],
          do: item

    id = seed(%{"input" => [user | items]}, nil, true)
    request = Accretion.load_for_accretion(id)
    assert {:ok, _} = Accretion.accrete(request, request.body)

    assert [
             {"commit", "51de832", "exact", "call-1"},
             {"pull_request", "https://github.com/example/repo/pull/7", "exact", "call-3"}
           ] =
             Repo.all(
               from o in Output,
                 where: o.session_id == ^request.derived_session_id,
                 order_by: o.kind,
                 select: {o.kind, o.locator, o.confidence, o.tool_use_id}
             )
  end

  describe "the synthetic Codex request fixture" do
    test "accretes the conversation its `input` carries" do
      id = seed(codex_body())

      request = Accretion.load_for_accretion(id)
      assert {:ok, count} = Accretion.accrete(request, request.body)
      assert count > 0

      rows = thread(id)

      # Two user turns, the assistant's tool call, and its result — the four
      # messages `Ixway.Dialect.Responses.block_sections/1` projects out of
      # the nine `input` items. The four `developer` items are instructions
      # and belong to the system section, not the thread.
      assert Enum.map(rows, & &1.role) == ["user", "user", "assistant", "user"]

      # A Responses body states its thread as plainly as a Messages body
      # does; the shape differs, the provenance does not (ADR-0036).
      assert Enum.map(rows, & &1.provenance) == List.duplicate("client", 4)

      # Turns are what carry a label and what spend attaches to. A
      # `tool_result`-only user message continues its turn rather than
      # opening one.
      assert Enum.map(rows, & &1.turn_boundary) == [true, true, false, false]
    end

    test "the thread it accretes is the one settlement hashed" do
      # The `message_blocks -> content_blocks` foreign key is the enforcement:
      # if `thread_messages/1` and `Blocks.walk/1` disagreed about which
      # messages a Responses body states, this insert would be refused.
      id = seed(codex_body())
      request = Accretion.load_for_accretion(id)

      assert {:ok, _count} = Accretion.accrete(request, request.body)
      assert thread(id) != []
    end

    test "is never marked accreted over an empty thread" do
      # The hazard that makes the classifier change unshippable on its own.
      # `unreadable?/2` only guards a *missing* capture, so an in-thread
      # request whose body reads as zero messages is marked done and can
      # never be retried.
      id = seed(codex_body())
      request = Accretion.load_for_accretion(id)
      Accretion.accrete(request, request.body)

      assert [] ==
               Repo.all(
                 from(r in "gateway_requests",
                   where: r.id == ^Ecto.UUID.dump!(id) and not is_nil(r.accreted_at),
                   where: coalesce(r.thread_len, 0) == 0,
                   select: r.id
                 )
               )
    end
  end

  defp codex_body, do: @fixture |> File.read!() |> Jason.decode!()

  # The request's thread, however accretion recorded it (ADR-0144).
  defp thread(id) do
    ids = id |> Accretion.thread_rows() |> Enum.map(& &1.id)

    rows =
      Repo.all(
        from m in Message,
          where: m.id in ^ids,
          select:
            {m.id, %{role: m.role, provenance: m.provenance, turn_boundary: m.turn_boundary}}
      )
      |> Map.new()

    Enum.map(ids, &Map.fetch!(rows, &1))
  end

  defp seed(body, parent \\ nil, store_content? \\ false) do
    {blocks, message_count} = Blocks.walk_counted(body)
    id = Ecto.UUID.generate()
    session_id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    {:ok, key, _token} = Keys.create_key(%{name: "resp-#{System.unique_integer([:positive])}"})

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        source: "client_header",
        started_at: now,
        last_seen_at: now,
        request_count: 1,
        inserted_at: now,
        updated_at: now
      }
    ])

    row =
      Map.merge(Store.request_fields(blocks), %{
        id: Ecto.UUID.dump!(id),
        virtual_key_id: Ecto.UUID.dump!(key.id),
        session_id: "responses-#{System.unique_integer([:positive])}",
        session_source: "client_header",
        derived_session_id: Ecto.UUID.dump!(session_id),
        resolved_model: "gpt-5.6-terra",
        status: "ok",
        requested_at: now,
        completed_at: now,
        total_input_tokens: 100,
        usage: %{"input_tokens" => 100, "output_tokens" => 10},
        request_class: "main",
        class_method: "structural",
        class_confidence: "medium",
        in_thread: true,
        unpriced: true,
        interrupted: false,
        policy_source: "test",
        idempotency_key: :crypto.hash(:sha256, id),
        chain_id: "resp-test",
        chain_seq: System.unique_integer([:positive, :monotonic]),
        row_hash: :crypto.hash(:sha256, "resp-row-" <> id),
        hash_version: 1,
        inserted_at: now
      })

    row =
      if parent do
        inherited =
          Repo.one!(
            from r in "gateway_requests",
              where: r.id == ^Ecto.UUID.dump!(parent),
              select: map(r, [:virtual_key_id, :session_id, :derived_session_id])
          )

        row |> Map.merge(inherited) |> Map.put(:prefix_parent_id, Ecto.UUID.dump!(parent))
      else
        row
      end

    Repo.insert_all("gateway_requests", [row])
    Store.put(id, blocks, store_content?, :input, message_count: message_count)

    Repo.insert_all("raw_captures", [
      %{
        id: Ecto.UUID.bingenerate(),
        gateway_request_id: Ecto.UUID.dump!(id),
        method: "POST",
        path: "/v1/responses",
        request_body: Jason.encode!(body),
        chunk_timings: [],
        inserted_at: now
      }
    ])

    id
  end
end
