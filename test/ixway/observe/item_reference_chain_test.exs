defmodule Ixway.Observe.ItemReferenceChainTest do
  @moduledoc """
  A Responses client that stores its responses (`store: true`) can resend
  its history with each earlier output item replaced by an `item_reference`
  to its id, and no `previous_response_id`. The Vercel AI SDK does this by
  default for assistant text, reasoning and provider-executed tool calls.

  End to end through the gateway: the stub upstream mints output item ids,
  settlement records them on the request that produced them and the last
  referenced id on the request that names it, and derivation reads both.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.{Accretion, Derive, Message, RequestRecord, Settlement, TokenAttribution}
  alias Ixway.Observe.Blocks.Sequence
  alias IxwayWeb.Plugs.Gateway

  @model "gpt-stored-items-stub"

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    # Turn N answers with response `resp_turnN` holding one message item
    # `msg_turnN`. A turn's prompt is the previous prompt, its reply and the
    # new user message, as the provider expands the references.
    @turns %{
      "turn 1" => {"turn1", 100, 40, "Paris."},
      "turn 2" => {"turn2", 160, 15, "About 2.1 million."},
      "turn 3" => {"turn3", 190, 10, "Yes."},
      "turn 4" => {"turn4", 220, 10, "In summer."},
      "turn 5" => {"turn5", 250, 10, "By train."}
    }

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = Jason.decode!(raw)
      %{"content" => text} = body["input"] |> List.last()
      {id, input, output, reply} = Map.fetch!(@turns, text)

      response = %{
        "id" => "resp_" <> id,
        "object" => "response",
        "created_at" => 0,
        "status" => "completed",
        "model" => body["model"],
        "store" => true,
        "output" => [
          %{"type" => "reasoning", "id" => "rs_" <> id, "summary" => []},
          %{
            "type" => "message",
            "id" => "msg_" <> id,
            "role" => "assistant",
            "status" => "completed",
            "content" => [%{"type" => "output_text", "text" => reply, "annotations" => []}]
          }
        ],
        "usage" => %{
          "input_tokens" => input,
          "output_tokens" => output,
          "total_tokens" => input + output,
          "input_tokens_details" => %{"cached_tokens" => 0},
          "output_tokens_details" => %{"reasoning_tokens" => 0}
        }
      }

      conn
      |> put_resp_header("content-type", "application/json")
      |> send_resp(200, Jason.encode!(response))
    end

    def start do
      pid =
        ExUnit.Callbacks.start_supervised!(
          {Bandit, plug: __MODULE__, scheme: :http, ip: :loopback, port: 0},
          id: make_ref()
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
      "http://127.0.0.1:#{port}"
    end
  end

  setup do
    on_exit(fn -> Observe.sync() end)

    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stored-items-responses",
          dialect: :responses,
          engine: :cloud,
          base_url: Upstream.start(),
          auth: :none,
          models: [@model, @model <> "-mini"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "items-#{System.unique_integer([:positive])}"})
    {:ok, _key, other} = Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})
    %{token: token, other: other}
  end

  defp user(text), do: %{"role" => "user", "content" => text}

  defp ref(:typed, id), do: %{"type" => "item_reference", "id" => id}
  defp ref(:untyped, id), do: %{"id" => id}
  defp ref(:null_type, id), do: %{"type" => nil, "id" => id}

  defp respond(token, input, opts \\ []) do
    body =
      Map.merge(
        %{"model" => Keyword.get(opts, :model, @model), "store" => true, "input" => input},
        Keyword.get(opts, :body, %{})
      )

    conn =
      Enum.reduce(
        Keyword.get(opts, :headers, []),
        conn(:post, "/v1/responses", Jason.encode!(body)),
        fn {name, value}, conn -> put_req_header(conn, name, value) end
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Gateway.call([])

    assert conn.status == 200, conn.resp_body
    response_id = Jason.decode!(conn.resp_body)["id"]

    Observe.sync()

    record =
      Repo.one!(
        from r in RequestRecord,
          where: r.served_response_id == ^response_id,
          order_by: [desc: r.requested_at],
          limit: 1
      )

    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => record.id}})
    row(record.id)
  end

  defp row(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == type(^id, :binary_id),
        select: %{
          id: type(r.id, Ecto.UUID),
          served_item_ids: r.served_item_ids,
          item_reference_id: r.item_reference_id,
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          prefix_link: r.prefix_link,
          prefix_delta: r.prefix_delta,
          prefix_break: r.prefix_break,
          prefix_break_detail: r.prefix_break_detail,
          derived_session_id: type(r.derived_session_id, Ecto.UUID),
          session_method: r.session_method,
          attribution_basis: r.attribution_basis,
          thread_len: r.thread_len,
          request_class: r.request_class,
          request_subclass: r.request_subclass,
          class_method: r.class_method,
          class_confidence: r.class_confidence,
          in_thread: r.in_thread
        }
    )
  end

  defp roles(request_id) do
    request_id
    |> Accretion.thread_rows()
    |> Enum.map(fn %{id: id} -> Repo.get!(Message, id).role end)
  end

  # OpenAI lets a reference omit its `type` or send it as null. Each spelling
  # must be followed exactly as the others are.
  for spelling <- [:typed, :untyped, :null_type] do
    test "#{spelling}: settlement records the output item ids and the last referenced one", %{
      token: token
    } do
      first = respond(token, [user("turn 1")])

      second =
        respond(token, [
          user("turn 1"),
          ref(unquote(spelling), "rs_turn1"),
          ref(unquote(spelling), "msg_turn1"),
          user("turn 2")
        ])

      assert first.served_item_ids == ["rs_turn1", "msg_turn1"]
      assert is_nil(first.item_reference_id)
      assert second.item_reference_id == "msg_turn1"
    end

    test "#{spelling}: a referenced reply is an earlier turn: linked, classed and threaded", %{
      token: token
    } do
      first = respond(token, [user("turn 1")])

      second =
        respond(token, [
          user("turn 1"),
          ref(unquote(spelling), "rs_turn1"),
          ref(unquote(spelling), "msg_turn1"),
          user("turn 2")
        ])

      third =
        respond(token, [
          user("turn 1"),
          ref(unquote(spelling), "rs_turn1"),
          ref(unquote(spelling), "msg_turn1"),
          user("turn 2"),
          ref(unquote(spelling), "rs_turn2"),
          ref(unquote(spelling), "msg_turn2"),
          user("turn 3")
        ])

      # The history is resent, so the content path links it as before.
      assert {second.prefix_parent_id, second.prefix_link, second.prefix_delta} ==
               {first.id, "content", 60}

      assert third.prefix_parent_id == second.id
      assert third.derived_session_id == first.derived_session_id

      # The opening request has no reply before it; later ones do, by reference.
      assert {first.request_class, first.in_thread} == {"utility", false}
      assert {second.request_class, second.in_thread} == {"main", true}

      # Each reference holds the place of the reply it names.
      assert roles(third.id) == [
               "user",
               "assistant",
               "assistant",
               "user",
               "assistant",
               "assistant",
               "user"
             ]
    end

    test "#{spelling}: the delta covers the reply a reference carried", %{token: token} do
      first = respond(token, [user("turn 1")])

      second =
        respond(token, [
          user("turn 1"),
          ref(unquote(spelling), "rs_turn1"),
          ref(unquote(spelling), "msg_turn1"),
          user("turn 2")
        ])

      reply = output_text_hashes(first.id)
      assert [_reply_hash] = reply

      shares =
        Repo.all(
          from a in TokenAttribution,
            where: a.gateway_request_id == ^second.id and a.direction == "input",
            select: {a.block_hash, a.tokens}
        )

      assert second.attribution_basis == "delta"
      assert Enum.sum(Enum.map(shares, &elem(&1, 1))) == 60
      assert Enum.any?(shares, fn {hash, tokens} -> hash in reply and tokens > 0 end)
    end

    test "#{spelling}: across a model change, the referenced item carries the session and the thread",
         %{token: token} do
      first = respond(token, [user("turn 1")])

      second =
        respond(
          token,
          [
            user("turn 1"),
            ref(unquote(spelling), "rs_turn1"),
            ref(unquote(spelling), "msg_turn1"),
            user("turn 2")
          ],
          model: @model <> "-mini"
        )

      assert is_nil(second.prefix_parent_id)
      assert second.prefix_break == "model_switch"

      assert %{
               "reference_id" => reference,
               "item_reference" => "bridged",
               "item_reference_parent_id" => named,
               "session_bridge" => bridge
             } = second.prefix_break_detail

      assert {reference, named, bridge} == {first.id, first.id, first.id}
      assert second.derived_session_id == first.derived_session_id
      assert second.session_method == "response_bridged"
      assert second.attribution_basis == "full"
      assert roles(second.id) == ["user", "assistant", "assistant", "user"]
    end

    test "#{spelling}: after a model change, the thread continues without copying the history",
         %{token: token} do
      first = respond(token, [user("turn 1")])

      second =
        respond(token, [user("turn 1"), ref(unquote(spelling), "msg_turn1"), user("turn 2")])

      third =
        respond(
          token,
          [
            user("turn 1"),
            ref(unquote(spelling), "msg_turn1"),
            user("turn 2"),
            ref(unquote(spelling), "msg_turn2"),
            user("turn 3")
          ],
          model: @model <> "-mini"
        )

      assert third.prefix_break == "model_switch"
      assert third.prefix_break_detail["reference_id"] == second.id
      assert third.derived_session_id == first.derived_session_id
      assert third.thread_len == 5

      # The second turn minted the first three messages; the third adds two.
      assert Repo.aggregate(
               from(m in Message,
                 join: r in RequestRecord,
                 on: r.id == m.first_request_id,
                 where: r.derived_session_id == ^first.derived_session_id
               ),
               :count
             ) == 5
    end

    test "#{spelling}: a changed system prompt is diagnosed against the request the reference names",
         %{token: token} do
      first = respond(token, [%{"role" => "developer", "content" => "Be brief."}, user("turn 1")])

      second =
        respond(
          token,
          [
            %{"role" => "developer", "content" => "Be thorough."},
            user("turn 1"),
            ref(unquote(spelling), "msg_turn1"),
            user("turn 2")
          ]
        )

      assert is_nil(second.prefix_parent_id)
      assert second.prefix_break_detail["reference_id"] == first.id
      assert second.prefix_break_detail["session_bridge"] == first.id
      assert second.session_method == "response_bridged"
      assert second.derived_session_id == first.derived_session_id
    end

    test "#{spelling}: a subagent referencing the parent's items joins its session, not its thread",
         %{token: token} do
      first = respond(token, [user("turn 1")])

      second =
        respond(token, [user("turn 1"), ref(unquote(spelling), "msg_turn1"), user("turn 2")],
          headers: [{"x-ixway-agent-id", "helper"}]
        )

      assert is_nil(second.prefix_parent_id)
      assert second.prefix_break_detail["item_reference"] == "agent_differs"
      assert second.prefix_break_detail["session_bridge"] == first.id
      refute second.prefix_break_detail["reference_id"] == first.id
      assert second.session_method == "response_bridged"
      assert second.derived_session_id == first.derived_session_id
    end

    test "#{spelling}: an item another key produced does not bridge", %{
      token: token,
      other: other
    } do
      _first = respond(token, [user("turn 1")])

      second =
        respond(other, [user("turn 1"), ref(unquote(spelling), "msg_turn1"), user("turn 2")])

      assert is_nil(second.prefix_parent_id)
      assert second.prefix_break_detail["item_reference"] == "unresolved"
      refute Map.has_key?(second.prefix_break_detail, "session_bridge")
      assert second.session_method == "opened"
    end
  end

  test "a reference that omits its type is recorded, and an item that carries an id is not" do
    message = %{"id" => "msg_later", "role" => "assistant", "content" => "Paris."}

    for reference <- [
          ref(:typed, "msg_turn1"),
          %{"id" => "msg_turn1"},
          %{"type" => nil, "id" => "msg_turn1"}
        ] do
      input = [
        user("turn 1"),
        ref(:typed, "rs_turn1"),
        reference,
        message,
        Map.put(message, "type", "message"),
        %{"type" => "function_call", "id" => "fc_later", "call_id" => "call_1"},
        user("turn 2")
      ]

      assert Settlement.item_reference_id(%{"input" => input}, :responses) == "msg_turn1"
      assert Settlement.item_reference_id(%{"input" => input}, :openai_chat) == nil
    end

    assert Settlement.item_reference_id(%{"input" => [message, user("turn 2")]}, :responses) ==
             nil
  end

  test "every spelling is observed as the same turn: class, thread, block hash and charge",
       %{token: token} do
    observed =
      for spelling <- [:typed, :untyped, :null_type] do
        # A session of its own, so each conversation is opened afresh.
        opts = [headers: [{"x-ixway-session-id", "spelling-#{spelling}"}]]
        _first = respond(token, [user("turn 1")], opts)
        reference = [ref(spelling, "rs_turn1"), ref(spelling, "msg_turn1")]
        second = respond(token, [user("turn 1")] ++ reference ++ [user("turn 2")], opts)

        assert {second.request_class, second.in_thread} == {"main", true}

        second
        |> Map.take(~w(request_class request_subclass class_method class_confidence in_thread
                       thread_len prefix_link prefix_delta attribution_basis)a)
        |> Map.merge(%{
          roles: roles(second.id),
          hashes: second.id |> Sequence.input_blocks() |> Enum.map(& &1.hash)
        })
      end

    assert [typed, typed, typed] = observed
    assert length(typed.hashes) == 4
  end

  test "an item that carries an id but is not a reference keeps the class it had",
       %{token: token} do
    # A message with a role is a reply the client replayed, typed or not.
    for message <- [
          %{"id" => "msg_x", "role" => "assistant", "content" => "Paris."},
          %{"id" => "msg_x", "type" => "message", "role" => "assistant", "content" => "Paris."}
        ] do
      turn = respond(token, [user("turn 1"), message, user("turn 2")])
      assert {turn.request_class, turn.in_thread} == {"main", true}
      assert roles(turn.id) == ["user", "assistant", "user"]
      assert is_nil(turn.item_reference_id)
    end

    # Neither a user message with an id nor an item Ixway does not project
    # stands for an earlier reply.
    for item <- [
          %{"id" => "msg_y", "role" => "user", "content" => "And?"},
          %{
            "id" => "fs_y",
            "type" => "file_search_call",
            "status" => "completed",
            "queries" => []
          }
        ] do
      turn = respond(token, [user("turn 1"), item, user("turn 2")])
      assert {turn.request_class, turn.request_subclass} == {"utility", "probe"}
      refute turn.in_thread
      assert is_nil(turn.item_reference_id)
    end
  end

  test "a conversation whose earlier turns were stored without their references joins up",
       %{token: token} do
    first = respond(token, [user("turn 1")])

    # A turn settled while an untyped reference was skipped has the blocks of
    # the same request without it, and names no referenced item.
    second = respond(token, [user("turn 1"), user("turn 2")])
    assert {second.request_class, second.in_thread} == {"utility", false}

    history = [
      user("turn 1"),
      ref(:untyped, "msg_turn1"),
      user("turn 2"),
      ref(:untyped, "msg_turn2")
    ]

    third = respond(token, history ++ [user("turn 3")])

    # Content links the new turn to the last request it extends, which is the
    # opening one: the stored second turn lacks the reference between them.
    assert {third.prefix_parent_id, third.prefix_link} == {first.id, "content"}
    assert third.derived_session_id == first.derived_session_id
    assert second.derived_session_id == first.derived_session_id
    assert {third.request_class, third.in_thread} == {"main", true}
    assert roles(third.id) == ["user", "assistant", "user", "assistant", "user"]

    # Across a model change only the reference can link it, and the item it
    # names was recorded on the stored turn that produced it.
    switched = respond(token, history ++ [user("turn 3")], model: @model <> "-mini")
    assert switched.prefix_break_detail["item_reference_parent_id"] == second.id
    assert switched.session_method == "response_bridged"
    assert switched.derived_session_id == first.derived_session_id
    assert {switched.request_class, switched.in_thread} == {"main", true}

    # Nothing a later turn does rewrites what is stored.
    assert row(first.id) == first
    assert row(second.id) == second
  end

  # Tool-less turns were probes outside the thread; turns with tools were
  # already in it.
  for {label, body, classes, counts} <- [
        {"without tools", %{}, List.duplicate({"utility", false}, 3), {9, 5}},
        {"with tools", %{"tools" => [%{"type" => "function", "name" => "read"}]},
         List.duplicate({"main", true}, 3), {11, 7}}
      ] do
    test "a conversation that spans the change, #{label}", %{token: token, other: other} do
      opts = [body: unquote(Macro.escape(body))]
      turn = &user("turn #{&1}")

      history = fn last ->
        Enum.flat_map(1..(last - 1)//1, &[turn.(&1), ref(:untyped, "msg_turn#{&1}")]) ++
          [turn.(last)]
      end

      # The control reads every reference. In the other conversation the first
      # three turns are stored as they were while references were skipped.
      control = for n <- 1..5, do: respond(other, history.(n), opts)
      stored = for n <- 1..3, do: respond(token, Enum.map(1..n, turn), opts)
      later = for n <- 4..5, do: respond(token, history.(n), opts)
      spanning = stored ++ later

      # The first turn after the change links to the opening request, the only
      # stored one it extends, and is charged everything since. The next turn
      # is charged its own growth again.
      assert Enum.map(control, & &1.prefix_delta) == [nil, 60, 30, 30, 30]
      assert Enum.map(spanning, & &1.prefix_delta) == [nil, 60, 30, 120, 30]
      assert Enum.map(control, &attributed/1) == [100, 60, 30, 30, 30]
      assert Enum.map(spanning, &attributed/1) == [100, 60, 30, 120, 30]

      # What the provider reported, which is what is billed, is the same.
      assert Enum.map(spanning, &usage/1) == Enum.map(control, &usage/1)

      assert [_session] = spanning |> Enum.map(& &1.derived_session_id) |> Enum.uniq()
      assert Enum.map(stored, &{&1.request_class, &1.in_thread}) == unquote(Macro.escape(classes))

      assert Enum.map(later, &{&1.request_class, &1.in_thread}) == [
               {"main", true},
               {"main", true}
             ]

      # Five questions and four replies, each once. Turns already in a thread
      # are stored again beside the references that now separate them.
      assert message_counts(control) == {9, 5}
      assert message_counts(spanning) == unquote(Macro.escape(counts))

      assert roles(List.last(spanning).id) == roles(List.last(control).id)
    end
  end

  # The input tokens attributed to one request's blocks.
  defp attributed(%{id: id}) do
    Repo.one(
      from a in TokenAttribution,
        where: a.gateway_request_id == ^id and a.direction == "input",
        select: coalesce(sum(a.tokens), 0)
    )
  end

  defp usage(%{id: id}), do: Repo.get!(RequestRecord, id).usage

  # Stored messages, and how many of them open a turn, in one conversation.
  defp message_counts([%{derived_session_id: session} | _rest]) do
    Repo.one(
      from m in Message,
        join: r in RequestRecord,
        on: r.id == m.first_request_id,
        where: r.derived_session_id == ^session,
        select: {count(m.id), filter(count(m.id), m.turn_boundary)}
    )
  end

  defp output_text_hashes(request_id) do
    Repo.all(
      from rb in "request_blocks",
        join: c in "content_blocks",
        on: c.hash == rb.block_hash,
        where:
          rb.gateway_request_id == type(^request_id, :binary_id) and rb.direction == "output" and
            c.block_type == "text",
        order_by: rb.position,
        select: rb.block_hash
    )
  end
end
