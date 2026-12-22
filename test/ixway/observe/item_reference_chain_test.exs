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
      "turn 3" => {"turn3", 190, 10, "Yes."}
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
  defp ref(id), do: %{"type" => "item_reference", "id" => id}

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
          in_thread: r.in_thread
        }
    )
  end

  defp roles(request_id) do
    request_id
    |> Accretion.thread_rows()
    |> Enum.map(fn %{id: id} -> Repo.get!(Message, id).role end)
  end

  test "settlement records the output item ids and the last referenced one", %{token: token} do
    first = respond(token, [user("turn 1")])
    second = respond(token, [user("turn 1"), ref("rs_turn1"), ref("msg_turn1"), user("turn 2")])

    assert first.served_item_ids == ["rs_turn1", "msg_turn1"]
    assert is_nil(first.item_reference_id)
    assert second.item_reference_id == "msg_turn1"
  end

  test "a reference that omits its type is recorded, and an item that carries an id is not" do
    message = %{"id" => "msg_later", "role" => "assistant", "content" => "Paris."}

    for reference <- [
          ref("msg_turn1"),
          %{"id" => "msg_turn1"},
          %{"type" => nil, "id" => "msg_turn1"}
        ] do
      input = [
        user("turn 1"),
        ref("rs_turn1"),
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

  test "across a model change, a reference without a type carries the session", %{token: token} do
    first = respond(token, [user("turn 1")])

    second =
      respond(token, [user("turn 1"), %{"id" => "msg_turn1"}, user("turn 2")],
        model: @model <> "-mini"
      )

    assert second.item_reference_id == "msg_turn1"
    assert second.prefix_break_detail["session_bridge"] == first.id
    assert second.session_method == "response_bridged"
    assert second.derived_session_id == first.derived_session_id
  end

  test "a referenced reply is an earlier turn: linked, classed and threaded", %{token: token} do
    first = respond(token, [user("turn 1")])
    second = respond(token, [user("turn 1"), ref("rs_turn1"), ref("msg_turn1"), user("turn 2")])

    third =
      respond(token, [
        user("turn 1"),
        ref("rs_turn1"),
        ref("msg_turn1"),
        user("turn 2"),
        ref("rs_turn2"),
        ref("msg_turn2"),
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

  test "the delta covers the reply a reference carried", %{token: token} do
    first = respond(token, [user("turn 1")])
    second = respond(token, [user("turn 1"), ref("rs_turn1"), ref("msg_turn1"), user("turn 2")])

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

  test "across a model change, the referenced item carries the session and the thread",
       %{token: token} do
    first = respond(token, [user("turn 1")])

    second =
      respond(token, [user("turn 1"), ref("rs_turn1"), ref("msg_turn1"), user("turn 2")],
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

  test "after a model change, the thread continues without copying the history",
       %{token: token} do
    first = respond(token, [user("turn 1")])
    second = respond(token, [user("turn 1"), ref("msg_turn1"), user("turn 2")])

    third =
      respond(
        token,
        [user("turn 1"), ref("msg_turn1"), user("turn 2"), ref("msg_turn2"), user("turn 3")],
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

  test "a changed system prompt is diagnosed against the request the reference names",
       %{token: token} do
    first = respond(token, [%{"role" => "developer", "content" => "Be brief."}, user("turn 1")])

    second =
      respond(
        token,
        [
          %{"role" => "developer", "content" => "Be thorough."},
          user("turn 1"),
          ref("msg_turn1"),
          user("turn 2")
        ]
      )

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break_detail["reference_id"] == first.id
    assert second.prefix_break_detail["session_bridge"] == first.id
    assert second.session_method == "response_bridged"
    assert second.derived_session_id == first.derived_session_id
  end

  test "a subagent referencing the parent's items joins its session, not its thread",
       %{token: token} do
    first = respond(token, [user("turn 1")])

    second =
      respond(token, [user("turn 1"), ref("msg_turn1"), user("turn 2")],
        headers: [{"x-ixway-agent-id", "helper"}]
      )

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break_detail["item_reference"] == "agent_differs"
    assert second.prefix_break_detail["session_bridge"] == first.id
    refute second.prefix_break_detail["reference_id"] == first.id
    assert second.session_method == "response_bridged"
    assert second.derived_session_id == first.derived_session_id
  end

  test "an item another key produced does not bridge", %{token: token, other: other} do
    _first = respond(token, [user("turn 1")])
    second = respond(other, [user("turn 1"), ref("msg_turn1"), user("turn 2")])

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break_detail["item_reference"] == "unresolved"
    refute Map.has_key?(second.prefix_break_detail, "session_bridge")
    assert second.session_method == "opened"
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
