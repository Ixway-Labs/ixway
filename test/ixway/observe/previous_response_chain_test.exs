defmodule Ixway.Observe.PreviousResponseChainTest do
  @moduledoc """
  A Responses continuation that states only its new input and
  `previous_response_id` (`store: true`, server-side state) links to the
  request whose response it continues.

  End to end through the gateway: the plug relays to a stub Responses
  upstream that mints a response id per turn, settlement records the
  provider's `served_response_id` on the first request and the client's
  `previous_response_id` on the second, and derivation links them. Raw
  capture is on; the link must not depend on it.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe

  alias Ixway.Observe.{
    Accretion,
    Derive,
    Message,
    PrefixGraph,
    RequestRecord,
    Sessions,
    TokenAttribution,
    ToolCalls
  }

  alias Ixway.Query.Filter
  alias IxwayWeb.Plugs.Gateway

  @model "gpt-stateful-stub"

  defmodule Upstream do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    # Turn N answers with id `resp_turnN`. Usage follows what a stateful
    # provider reports: turn 2's prompt is turn 1's prompt (100), its reply
    # (40) and the new user message (20).
    @turns %{
      "turn 1" => {"resp_turn1", 100, 40, "Paris."},
      "turn 2" => {"resp_turn2", 160, 15, "About 2.1 million."},
      "turn 3" => {"resp_turn3", 190, 10, "Yes."},
      "other model" => {"resp_other", 170, 10, "Sure."},
      # A prompt smaller than its parent's: reasoning dropped at a new user
      # turn (models before gpt-5.6), server-side compaction or truncation.
      "shrunk" => {"resp_shrunk", 50, 10, "Ok."},
      # Smaller than turn 2's prompt (160) but larger than turn 1's (100).
      "shrunk to fit" => {"resp_fit", 130, 10, "Fine."},
      # Prompts large enough to be cached (1,024 tokens on OpenAI), for the
      # cache-read guard on the walk. The last element is the cached part.
      "big 1" => {"resp_big1", 2000, 40, "Sure.", 0},
      "big 2" => {"resp_big2", 2600, 40, "Done.", 1920},
      # Smaller than big 2, fits big 1 by size: reasoning dropped, so the
      # front of the prompt is still read from cache...
      "big shrunk warm" => {"resp_warm", 2300, 10, "Ok.", 1920},
      # ...or truncated, so little of it is.
      "big shrunk cold" => {"resp_cold", 2300, 10, "Ok.", 256},
      # ...or reports nothing about its cache, which is no evidence.
      "big shrunk unreported" => {"resp_unreported", 2300, 10, "Ok.", nil},
      # A reply long enough for a replaying client's next turn to carry a
      # content bridge (`sessions.min_bridge_chars`).
      "long answer" =>
        {"resp_long", 100, 80, String.duplicate("A long and carefully considered answer. ", 8)},
      # An agent loop: the reply is a tool call, and the continuation sends
      # only its output.
      "use the tool" => {"resp_call", 120, 20, {:call, "call_1", "read_file"}},
      {:output, "call_1"} => {"resp_after_call", 150, 8, "It says hello."}
    }

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = Jason.decode!(raw)

      {id, input, output, reply, cached} =
        case Map.fetch!(@turns, turn(body["input"])) do
          {id, input, output, reply} -> {id, input, output, reply, 0}
          full -> full
        end

      response = %{
        "id" => id,
        "object" => "response",
        "created_at" => 0,
        "status" => "completed",
        "model" => body["model"],
        "previous_response_id" => body["previous_response_id"],
        "store" => Map.get(body, "store", true),
        "output" => [output_item(id, reply)],
        "usage" => %{
          "input_tokens" => input,
          "output_tokens" => output,
          "total_tokens" => input + output,
          "input_tokens_details" => %{"cached_tokens" => cached},
          "output_tokens_details" => %{"reasoning_tokens" => 0}
        }
      }

      conn
      |> put_resp_header("content-type", "application/json")
      |> send_resp(200, Jason.encode!(response))
    end

    defp turn(input) when is_list(input) do
      case List.last(input) do
        %{"type" => "function_call_output", "call_id" => call} -> {:output, call}
        %{"role" => "user", "content" => text} -> text
      end
    end

    defp output_item(id, {:call, call_id, name}),
      do: %{
        "type" => "function_call",
        "id" => "fc_" <> id,
        "call_id" => call_id,
        "name" => name,
        "arguments" => ~s({"path":"hello.txt"}),
        "status" => "completed"
      }

    defp output_item(id, text),
      do: %{
        "type" => "message",
        "id" => "msg_" <> id,
        "role" => "assistant",
        "status" => "completed",
        "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
      }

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
          id: "stateful-responses",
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

    {:ok, _key, token} =
      Keys.create_key(%{name: "stateful-#{System.unique_integer([:positive])}"})

    {:ok, _key, other} = Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})
    %{token: token, other: other}
  end

  defp respond(token, text, opts \\ []) do
    body =
      %{
        "model" => Keyword.get(opts, :model, @model),
        "store" => Keyword.get(opts, :store, true),
        "input" => Keyword.get_lazy(opts, :input, fn -> input_items(text) end)
      }
      |> Map.merge(Keyword.get(opts, :body, %{}))
      |> then(fn body ->
        case Keyword.get(opts, :previous) do
          nil -> body
          previous -> Map.put(body, "previous_response_id", previous)
        end
      end)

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

    # The settlement job deduplicates on the row; derive it directly.
    derive(record.id, Keyword.get(opts, :unresolved, false))
    {row(record.id), response_id}
  end

  defp derive(id, false), do: assert(:ok = perform(id))

  # A child whose named parent is not there waits out a short grace for a
  # parent still being written, then settles as a root.
  defp derive(id, true) do
    assert {:snooze, _seconds} = perform(id)

    Repo.update_all(
      from(r in "gateway_requests", where: r.id == type(^id, :binary_id)),
      set: [completed_at: DateTime.add(DateTime.utc_now(), -60, :second)]
    )

    assert :ok = perform(id)
  end

  defp perform(id), do: Derive.perform(%Oban.Job{args: %{"request_id" => id}})

  defp input_items({:output, call_id}),
    do: [%{"type" => "function_call_output", "call_id" => call_id, "output" => "hello"}]

  defp input_items(text), do: [%{"type" => "message", "role" => "user", "content" => text}]

  # Schemaless: the derived columns are not all on `RequestRecord`.
  defp row(id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == type(^id, :binary_id),
        select: %{
          id: type(r.id, Ecto.UUID),
          served_response_id: r.served_response_id,
          previous_response_id: r.previous_response_id,
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          prefix_link: r.prefix_link,
          prefix_delta: r.prefix_delta,
          prefix_break: r.prefix_break,
          prefix_break_detail: r.prefix_break_detail,
          total_input_tokens: r.total_input_tokens,
          derived_session_id: type(r.derived_session_id, Ecto.UUID),
          session_method: r.session_method,
          identity_conflict: r.identity_conflict,
          attribution_basis: r.attribution_basis,
          attribution_budget: r.attribution_budget,
          thread_len: r.thread_len,
          request_class: r.request_class,
          in_thread: r.in_thread
        }
    )
  end

  test "a continuation links to the request whose response it continues", %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, _} = respond(token, "turn 2", previous: first_id)

    assert first.served_response_id == "resp_turn1"
    assert second.previous_response_id == "resp_turn1"

    assert second.prefix_parent_id == first.id
    assert second.prefix_link == "previous_response"
    assert is_nil(second.prefix_break)
    # The provider-side prompt grew by the parent's reply and the new input.
    assert second.prefix_delta == 60
    assert second.derived_session_id == first.derived_session_id
    assert second.session_method == "inherited"
    assert second.attribution_basis == "delta"
    assert second.attribution_budget == 60

    # The opening request has no reply before it, as in any chat; the
    # continuation has one, stored by the provider.
    assert {first.request_class, first.in_thread} == {"utility", false}
    assert {second.request_class, second.in_thread} == {"main", true}
  end

  test "a linked conversation is not housekeeping-only, even when every request is utility",
       %{token: token} do
    # Capped one-shot sized: both requests class `utility/one_shot`, so only
    # the link says the session holds a conversation.
    capped = [body: %{"max_output_tokens" => 256}]
    {first, first_id} = respond(token, "turn 1", capped)
    {second, _} = respond(token, "turn 2", [previous: first_id] ++ capped)

    assert {first.request_class, second.request_class} == {"utility", "utility"}
    assert second.prefix_parent_id == first.id

    housekeeping = fn value ->
      Filter.put(Filter.new(:sessions), {:housekeeping_only, :eq, value})
    end

    assert [%{id: session, housekeeping_only: false}] =
             Sessions.overview(filter: housekeeping.(false))

    assert session == first.derived_session_id
    assert Sessions.overview(filter: housekeeping.(true)) == []
  end

  describe "capped turns joined only across a model change" do
    # Both requests are capped one-shots (`utility`), and the model change
    # keeps them from linking, so only the session bridge says the session
    # holds a conversation. Each path bridges it its own way.
    setup do
      %{
        capped: [body: %{"max_output_tokens" => 256}],
        housekeeping: fn value ->
          Filter.put(Filter.new(:sessions), {:housekeeping_only, :eq, value})
        end
      }
    end

    test "are not housekeeping-only when the provider's id bridges them",
         %{token: token, capped: capped, housekeeping: housekeeping} do
      {first, first_id} = respond(token, "turn 1", capped)

      {second, _} =
        respond(token, "other model", [previous: first_id, model: @model <> "-mini"] ++ capped)

      assert {first.request_class, second.request_class} == {"utility", "utility"}
      assert is_nil(second.prefix_parent_id)
      assert second.session_method == "response_bridged"

      assert [%{id: session, housekeeping_only: false}] =
               Sessions.overview(filter: housekeeping.(false))

      assert session == first.derived_session_id
      assert Sessions.overview(filter: housekeeping.(true)) == []
    end

    test "are not housekeeping-only when a replayed reply bridges them",
         %{token: token, capped: [body: cap], housekeeping: housekeeping} do
      {first, _} = respond(token, "long answer", store: false, body: cap)

      replayed = [
        %{"type" => "message", "role" => "user", "content" => "long answer"},
        %{
          "type" => "message",
          "role" => "assistant",
          "content" => [
            %{
              "type" => "output_text",
              "text" => String.duplicate("A long and carefully considered answer. ", 8)
            }
          ]
        },
        %{"type" => "message", "role" => "user", "content" => "other model"}
      ]

      {second, _} =
        respond(token, "other model",
          store: false,
          model: @model <> "-mini",
          body: Map.put(cap, "input", replayed)
        )

      assert {first.request_class, second.request_class} == {"utility", "utility"}
      assert is_nil(second.prefix_parent_id)
      assert second.prefix_break == "model_switch"
      assert second.session_method == "content_bridged"
      assert second.derived_session_id == first.derived_session_id

      assert [%{id: session, housekeeping_only: false}] =
               Sessions.overview(filter: housekeeping.(false))

      assert session == first.derived_session_id
      assert Sessions.overview(filter: housekeeping.(true)) == []
    end
  end

  test "the delta lands on the parent's reply and the new input, as a replay would",
       %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, _} = respond(token, "turn 2", previous: first_id)

    reply = output_hashes(first.id)
    assert [_reply_hash] = reply

    shares =
      Repo.all(
        from a in TokenAttribution,
          where: a.gateway_request_id == ^second.id and a.direction == "input",
          select: {a.block_hash, a.tokens}
      )

    assert Enum.sum(Enum.map(shares, &elem(&1, 1))) == 60
    assert Enum.any?(shares, fn {hash, tokens} -> hash in reply and tokens > 0 end)
    assert length(shares) == 2
  end

  test "the thread continues the parent's, with its reply between the turns", %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, second_id} = respond(token, "turn 2", previous: first_id)
    {third, _} = respond(token, "turn 3", previous: second_id)

    assert third.prefix_parent_id == second.id
    assert third.derived_session_id == first.derived_session_id

    roles =
      third.id
      |> Accretion.thread_rows()
      |> Enum.map(fn %{id: id} -> Repo.get!(Message, id).role end)

    assert roles == ["user", "assistant", "user", "assistant", "user"]
    assert third.thread_len == 5

    # Each message is minted once, on the request that first carried it.
    assert Repo.aggregate(
             from(m in Message,
               join: r in RequestRecord,
               on: r.id == m.first_request_id,
               where: r.derived_session_id == ^first.derived_session_id
             ),
             :count
           ) == 5
  end

  test "a tool result sent alone pairs with the call its parent made", %{token: token} do
    tools = [body: %{"tools" => [%{"type" => "function", "name" => "read_file"}]}]
    {first, first_id} = respond(token, "use the tool", tools)
    {second, _} = respond(token, {:output, "call_1"}, [previous: first_id] ++ tools)

    assert second.prefix_parent_id == first.id
    assert second.prefix_delta == 30
    assert {first.request_class, second.request_class} == {"main", "main"}

    assert [
             %{
               tool_name: "read_file",
               tool_use_id: "call_1",
               issued_request_id: issued,
               result_request_id: result,
               resolved: true
             }
           ] = ToolCalls.for_session(first.derived_session_id)

    assert {issued, result} == {first.id, second.id}
  end

  test "a previous_response_id from another key does not link", %{token: token, other: other} do
    {_first, first_id} = respond(token, "turn 1")
    {second, _} = respond(other, "turn 2", previous: first_id, unresolved: true)

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break == "root"
    assert second.prefix_break_detail["previous_response"] == "unresolved"
  end

  test "an unknown previous_response_id stays a root", %{token: token} do
    {second, _} = respond(token, "turn 2", previous: "resp_never_seen", unresolved: true)

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break == "root"
    assert second.prefix_break_detail["previous_response"] == "unresolved"
    assert second.attribution_basis == "full"
  end

  test "a continuation on a different model is a model switch, not a link", %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, _} = respond(token, "other model", previous: first_id, model: @model <> "-mini")

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break == "model_switch"
    assert second.prefix_break_detail["reference_id"] == first.id
    assert second.prefix_break_detail["previous_response"] == "model_differs"

    # Not priced against the parent, but still the conversation it continued.
    assert second.prefix_break_detail["previous_response_bridge"] == first.id
    assert second.derived_session_id == first.derived_session_id
    assert second.session_method == "response_bridged"
    assert second.attribution_basis == "full"
    assert second.thread_len == 3
  end

  test "a bridged continuation records a disagreeing session header", %{token: token} do
    header = [{"x-ixway-session-id", "first-chat"}]
    {first, first_id} = respond(token, "turn 1", headers: header)

    {second, _} =
      respond(token, "other model",
        previous: first_id,
        model: @model <> "-mini",
        headers: [{"x-ixway-session-id", "another-chat"}]
      )

    assert second.session_method == "response_bridged"
    assert second.derived_session_id == first.derived_session_id

    assert %{"kind" => "asserted_vs_derived", "asserted" => "another-chat"} =
             second.identity_conflict
  end

  test "a subagent forked from the parent's response joins its session, not its thread",
       %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {_second, second_id} = respond(token, "turn 2", previous: first_id)

    {subagent, _} =
      respond(token, "turn 3",
        previous: second_id,
        headers: [{"x-ixway-agent-id", "helper"}]
      )

    # Not the parent's turn: not linked, and nothing to continue.
    assert is_nil(subagent.prefix_parent_id)
    assert subagent.prefix_break_detail["previous_response"] == "agent_differs"
    refute Map.has_key?(subagent.prefix_break_detail, "previous_response_bridge")

    # But the same conversation, as a subagent is on the content path.
    assert subagent.prefix_break_detail["session_bridge"] == subagent_parent(second_id)
    assert subagent.derived_session_id == first.derived_session_id
    assert subagent.session_method == "response_bridged"

    # Its thread is its own: the parent's turns are not copied into it.
    assert subagent.thread_len == 1

    # But it re-read that chain, so its whole-prompt charge spreads over it.
    assert subagent.prefix_break_detail["previous_response_history"] ==
             [first.id, subagent_parent(second_id)]

    assert subagent.attribution_basis == "full"
    shares = input_shares(subagent.id)
    assert Enum.sum(Map.values(shares)) == subagent.attribution_budget
    assert Enum.all?(output_hashes(first.id), &(shares[&1] > 0))
  end

  test "a prompt smaller than the parent's is not differenced", %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, _} = respond(token, "shrunk", previous: first_id)

    assert is_nil(second.prefix_parent_id)
    assert second.prefix_break_detail["previous_response"] == "negative_delta"
    assert second.prefix_break_detail["previous_response_parent_id"] == first.id
    assert second.attribution_basis == "full"
    assert second.derived_session_id == first.derived_session_id
    assert second.session_method == "response_bridged"
  end

  test "a smaller prompt is measured against the nearest ancestor it covers",
       %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, second_id} = respond(token, "turn 2", previous: first_id)
    {third, _} = respond(token, "shrunk to fit", previous: second_id)

    # 130 is smaller than turn 2's 160, so the walk goes on to turn 1's 100.
    assert third.prefix_parent_id == first.id
    assert third.prefix_link == "previous_response"
    assert is_nil(third.prefix_break)
    assert third.prefix_delta == 30

    assert third.prefix_break_detail == %{
             "previous_response_via" => [second.id],
             "previous_response_parent_id" => second.id
           }

    assert third.session_method == "inherited"
    assert third.derived_session_id == first.derived_session_id
    assert {third.attribution_basis, third.attribution_budget} == {"delta", 30}

    # The delta spreads over everything since turn 1's prompt: its reply,
    # turn 2's message and reply, and the new message.
    shares = input_shares(third.id)
    assert Enum.sum(Map.values(shares)) == 30
    assert map_size(shares) == 4

    for hash <- output_hashes(first.id) ++ output_hashes(second.id),
        do: assert(Map.has_key?(shares, hash))

    # The thread continues the named request's, which holds turn 2.
    roles =
      third.id
      |> Accretion.thread_rows()
      |> Enum.map(fn %{id: id} -> Repo.get!(Message, id).role end)

    assert roles == ["user", "assistant", "user", "assistant", "user"]
  end

  test "the walk uses an ancestor the child read from cache", %{token: token} do
    {first, first_id} = respond(token, "big 1")
    {second, second_id} = respond(token, "big 2", previous: first_id)
    {third, _} = respond(token, "big shrunk warm", previous: second_id)

    # 1,920 of big 1's 2,000 tokens came from cache: the front survived.
    assert third.prefix_parent_id == first.id
    assert third.prefix_delta == 300
    assert third.prefix_break_detail["previous_response_via"] == [second.id]
  end

  test "the walk is skipped when the child read little of the ancestor from cache",
       %{token: token} do
    {first, first_id} = respond(token, "big 1")
    {second, second_id} = respond(token, "big 2", previous: first_id)
    {third, _} = respond(token, "big shrunk cold", previous: second_id)

    # 256 of 2,000: truncated or compacted, so not differenced against it.
    assert is_nil(third.prefix_parent_id)
    assert third.prefix_break_detail["previous_response"] == "negative_delta"
    assert third.prefix_break_detail["previous_response_walk"] == "cache_short"
    assert third.prefix_break_detail["previous_response_bridge"] == second.id
    assert third.prefix_break_detail["previous_response_history"] == [first.id, second.id]
    assert {third.attribution_basis, third.attribution_budget} == {"full", 2300}
    assert third.session_method == "response_bridged"
  end

  test "unreported cache reads do not skip the walk", %{token: token} do
    {first, first_id} = respond(token, "big 1")
    {_second, second_id} = respond(token, "big 2", previous: first_id)
    {third, _} = respond(token, "big shrunk unreported", previous: second_id)

    assert third.prefix_parent_id == first.id
    refute Map.has_key?(third.prefix_break_detail, "previous_response_walk")
  end

  test "a translated reply has no stored chain to walk or spread over", %{token: token} do
    {_first, first_id} = respond(token, "turn 1")
    {second, second_id} = respond(token, "turn 2", previous: first_id)
    {third, _} = respond(token, "shrunk to fit", previous: second_id)

    # Rows settled before stored state was kept to native backends could
    # have been served by a translated backend that got only the new turn.
    request =
      Repo.one!(
        from r in "gateway_requests",
          where: r.id == type(^third.id, :binary_id),
          select: %{
            id: type(r.id, Ecto.UUID),
            virtual_key_id: type(r.virtual_key_id, Ecto.UUID),
            agent_id: r.agent_id,
            resolved_model: r.resolved_model,
            requested_at: type(r.requested_at, :utc_datetime_usec),
            previous_response_id: r.previous_response_id,
            total_input_tokens: r.total_input_tokens,
            request_class: r.request_class
          }
      )

    assert {:ok, _ancestor, 30, [_named]} = PrefixGraph.response_parent(request)

    translated = Map.put(request, :served_response_id, "resp_ixway_" <> Ecto.UUID.generate())

    assert {:reject, "negative_delta", %{id: named}, rejected} =
             PrefixGraph.response_parent(translated)

    assert named == second.id
    assert rejected.named_chain == []
  end

  test "the ancestor walk stops at a different model", %{token: token} do
    {first, first_id} = respond(token, "turn 1", model: @model <> "-mini")
    {second, second_id} = respond(token, "turn 2", previous: first_id)
    {third, _} = respond(token, "shrunk to fit", previous: second_id)

    # Turn 1's prompt would fit by size, but is another model's count.
    assert is_nil(third.prefix_parent_id)
    assert third.prefix_break_detail["previous_response"] == "negative_delta"
    assert third.prefix_break_detail["previous_response_bridge"] == second.id
    assert third.prefix_break_detail["previous_response_history"] == [first.id, second.id]
    assert third.derived_session_id == second.derived_session_id
  end

  test "a whole-prompt charge spreads over the stored history, not the new message",
       %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, second_id} = respond(token, "turn 2", previous: first_id)

    {third, _} = respond(token, "other model", previous: second_id, model: @model <> "-mini")

    assert third.prefix_break == "model_switch"
    assert third.prefix_break_detail["previous_response_history"] == [first.id, second.id]

    # The budget, and so every total, is the whole prompt as before.
    assert {third.attribution_basis, third.attribution_budget} == {"full", 170}
    shares = input_shares(third.id)
    assert Enum.sum(Map.values(shares)) == 170

    # Turn 1's message and reply, turn 2's message and reply, the new message.
    assert map_size(shares) == 5

    for hash <- output_hashes(first.id) ++ output_hashes(second.id),
        do: assert(shares[hash] > 0)

    [new_message] = input_hashes(third.id)
    assert shares[new_message] < 170 / 2
  end

  test "a smaller prompt with no ancestor to fit spreads its whole charge over the history",
       %{token: token} do
    {first, first_id} = respond(token, "turn 1")
    {second, _} = respond(token, "shrunk", previous: first_id)

    assert second.prefix_break_detail["previous_response_history"] == [first.id]
    assert {second.attribution_basis, second.attribution_budget} == {"full", 50}

    shares = input_shares(second.id)
    assert Enum.sum(Map.values(shares)) == 50
    # Turn 1's message and reply, then the new message.
    assert map_size(shares) == 3
    assert Enum.all?(output_hashes(first.id), &(shares[&1] > 0))
  end

  test "a replaying client's model switch already spreads over its own history",
       %{token: token} do
    {_first, _} = respond(token, "turn 1", store: false)

    history = [
      %{"type" => "message", "role" => "user", "content" => "turn 1"},
      %{
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "output_text", "text" => "Paris."}]
      },
      %{"type" => "message", "role" => "user", "content" => "other model"}
    ]

    {second, _} =
      respond(token, "other model", store: false, input: history, model: @model <> "-mini")

    assert second.prefix_break == "model_switch"
    refute Map.has_key?(second.prefix_break_detail, "previous_response_history")
    assert {second.attribution_basis, second.attribution_budget} == {"full", 170}

    shares = input_shares(second.id)
    assert Enum.sum(Map.values(shares)) == 170
    assert map_size(shares) == 3
    assert Enum.all?(Map.values(shares), &(&1 > 0))
  end

  test "store: false requests without previous_response_id are unaffected", %{token: token} do
    {first, _} = respond(token, "turn 1", store: false)

    assert is_nil(first.previous_response_id)
    assert is_nil(first.prefix_link)
    assert first.prefix_break == "root"
    refute Map.has_key?(first.prefix_break_detail || %{}, "previous_response")
  end

  defp input_shares(request_id) do
    Repo.all(
      from a in TokenAttribution,
        where: a.gateway_request_id == ^request_id and a.direction == "input",
        select: {a.block_hash, a.tokens}
    )
    |> Enum.reduce(%{}, fn {hash, tokens}, acc ->
      Map.update(acc, hash, tokens, &(&1 + tokens))
    end)
  end

  defp input_hashes(request_id) do
    Repo.all(
      from v in "request_input_blocks",
        where: v.gateway_request_id == type(^request_id, :binary_id),
        order_by: v.position,
        select: v.block_hash
    )
  end

  defp subagent_parent(response_id) do
    Repo.one!(from r in RequestRecord, where: r.served_response_id == ^response_id, select: r.id)
  end

  defp output_hashes(request_id) do
    Repo.all(
      from rb in "request_blocks",
        where:
          rb.gateway_request_id == type(^request_id, :binary_id) and rb.direction == "output" and
            rb.prefix_visible,
        order_by: rb.position,
        select: rb.block_hash
    )
  end
end
