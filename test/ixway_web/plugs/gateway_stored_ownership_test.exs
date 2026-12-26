defmodule IxwayWeb.Plugs.GatewayStoredOwnershipTest do
  @moduledoc """
  Two projects behind one provider credential: neither can continue what the
  other stored, and everything else is relayed as it always was.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Accounts.Scope
  alias Ixway.{AccountsFixtures, ClosingAdapter, Execution}
  alias Ixway.Gateway.{Keys, Registry, StoredResponses}
  alias Ixway.Observe
  alias Ixway.Observe.{RequestRecord, StoredResponseLoader}
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.Plugs.Gateway.StoredOwnership
  alias IxwayWeb.RoutingVerdict

  setup do
    owner = self()

    upstream = fn conn, _opts ->
      {:ok, body, conn} = read_body(conn)
      send(owner, {:upstream, conn.request_path, body})
      respond(conn, Jason.decode!(body))
    end

    server = start_supervised!({Bandit, plug: upstream, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    original = Application.get_env(:ixway, Ixway.Gateway)
    limits = Application.get_env(:ixway, StoredResponses)

    native = fn id, auth, models, priority ->
      %{
        id: id,
        provider: :openai,
        dialect: :responses,
        base_url: url,
        auth: auth,
        models: models,
        priority: priority
      }
    end

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        native.(
          "shared",
          {:bearer, "shared-key"},
          ["shared-model", "failover-model", "stateless-model"],
          20
        ),
        native.("failing", {:bearer, "failing-key"}, ["failover-model"], 10),
        native.("passthrough", :client_passthrough, ["passthrough-model"], 10),
        native.("keyless", :none, ["keyless-model"], 10),
        # No raw dialect: relayed natively through the provider's own adapter.
        %{
          id: "openai",
          provider: :openai,
          engine: :cloud,
          base_url: url <> "/v1",
          auth: {:bearer, "openai-key"},
          models: ["gpt-5.6-sol"]
        },
        %{
          id: "chat",
          dialect: :openai_chat,
          engine: :vllm,
          base_url: url,
          auth: {:bearer, "chat-key"},
          models: ["chat-model", "busy-model"]
        }
      ],
      aliases: [],
      declared_capabilities:
        for {backend, model} <- [{"chat", "busy-model"}, {"shared", "shared-model"}] do
          %{backend: backend, model: model, class: :standard, capabilities: [:completion, :tools]}
        end,
      intents: [
        %{
          name: "ixway/late-native",
          capability: :standard,
          targets: [
            %{backend: "chat", model: "busy-model"},
            %{backend: "shared", model: "shared-model"}
          ],
          fallbacks: %{capacity: %{backend: "shared", model: "shared-model"}},
          mode: :enforce
        }
      ],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()
    StoredResponses.reset()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Application.put_env(:ixway, StoredResponses, limits)
      Registry.reload()
      StoredResponses.reset()
    end)

    {alpha, alpha_key} = project_key("alpha")
    {beta, _key} = project_key("beta")
    %{alpha: alpha, alpha_key: alpha_key, beta: beta}
  end

  defp project_key(name) do
    slug = "#{name}-#{System.unique_integer([:positive])}"
    {:ok, project} = Execution.create_project(%{name: slug, slug: slug})
    {:ok, key, token} = Keys.create_key(%{name: slug, project_id: project.id})
    Keys.warm_cache()
    {token, key}
  end

  describe "another project's stored state is refused" do
    for stream <- [false, true] do
      @tag :regression
      test "for the response and its items, created with stream: #{stream}", ctx do
        ids = create(ctx.alpha, %{"stream" => unquote(stream)})

        assert_not_found(ctx.beta, %{"previous_response_id" => ids.response}, 400, ids.response)

        for item <- [
              %{"type" => "item_reference", "id" => ids.message},
              %{"id" => ids.message},
              %{"type" => nil, "id" => ids.message},
              %{"type" => "reasoning", "id" => ids.reasoning, "summary" => []}
            ],
            stream <- [false, true] do
          assert_not_found(ctx.beta, %{"input" => [item], "stream" => stream}, 404, item["id"])
        end
      end
    end

    @tag :regression
    test "for an item that also carries content, which the provider would ignore", ctx do
      %{message: id} = create(ctx.alpha)
      message = %{"type" => "message", "role" => "assistant", "id" => id}

      for item <- [
            Map.put(message, "content", []),
            Map.put(message, "content", "Hello"),
            %{"role" => "assistant", "id" => id, "content" => []},
            %{"type" => "function_call", "id" => id, "call_id" => "c", "arguments" => ""},
            %{"type" => "custom_tool_call", "id" => id, "call_id" => "c", "input" => ""},
            %{"type" => "reasoning", "id" => id, "encrypted_content" => "opaque"}
          ] do
        assert_not_found(ctx.beta, %{"input" => [item]}, 404, id)
        assert_relayed(ctx.alpha, %{"input" => [item]})
      end
    end

    @tag :regression
    test "in every field that can name it, with whitespace around it or not", ctx do
      ids = create(ctx.alpha)
      call = %{"type" => "mcp_call", "approval_request_id" => ids.message}
      assert_not_found(ctx.beta, %{"input" => [call]}, 404, ids.message)

      padded = " #{ids.message}\n"
      assert_not_found(ctx.beta, %{"input" => [%{"id" => padded}]}, 404, ids.message)

      compared = %{"prompt_cache_options" => %{"comparison_response_id" => ids.response}}
      reply = post(ctx.beta, compared)
      assert reply.status == 400

      assert %{"param" => "prompt_cache_options.comparison_response_id"} =
               Jason.decode!(reply.resp_body)["error"]

      refute_received {:upstream, _, _}
      assert_relayed(ctx.alpha, compared)
    end

    @tag :regression
    test "without repeating the padding of an id, to the client or in the ledger", ctx do
      ids = create(ctx.alpha)
      padding = String.duplicate(" ", 1_000_000)

      for {fields, id} <- [
            {%{"input" => [%{"id" => padding <> ids.message <> padding}]}, ids.message},
            {%{"previous_response_id" => ids.response <> padding}, ids.response}
          ] do
        reply = post(ctx.beta, fields)
        assert reply.status in [400, 404]
        assert reply.resp_body =~ "'#{id}' not found"
        assert byte_size(reply.resp_body) < 1_000
        assert byte_size(Jason.encode!(row(reply).error)) < 1_000
      end

      # No recorded id is longer than 255 bytes, so neither is a refused one.
      long = String.duplicate("a", 256)
      StoredResponses.put([long], StoredResponses.owner(ctx.alpha_key), DateTime.utc_now())
      assert_relayed(ctx.beta, %{"previous_response_id" => long})
    end

    @tag :regression
    test "through OpenAI's own adapter, buffered and streamed", ctx do
      for stream <- [false, true] do
        fields = %{"model" => "gpt-5.6-sol", "stream" => stream}
        ids = create(ctx.alpha, fields)
        foreign = Map.put(fields, "previous_response_id", ids.response)
        assert_not_found(ctx.beta, foreign, 400, ids.response)
        assert_relayed(ctx.alpha, foreign)
      end
    end

    @tag :regression
    test "for a stream the client dropped, before settlement has run", ctx do
      body = Jason.encode!(%{"model" => "shared-model", "input" => "Go", "stream" => true})
      ctx.alpha |> request(body) |> ClosingAdapter.wrap(1) |> Gateway.call([])
      assert_receive {:upstream, "/v1/responses", ^body}

      [id] = for {id, _owner, _at} <- :ets.tab2list(:ixway_gateway_stored_responses), do: id
      assert "resp_" <> _ = id
      assert_not_found(ctx.beta, %{"previous_response_id" => id}, 400, id)
    end

    @tag :regression
    test "when a duplicate member hides it from a reader that keeps the first", ctx do
      %{response: id} = create(ctx.alpha)

      for body <- [
            ~s({"model":"shared-model","input":"Go","previous_response_id":null,) <>
              ~s("previous_response_id":"#{id}"}),
            ~s({"model":"shared-model","input":"Go","previous_response_id":"#{id}",) <>
              ~s("previous_response_id":null})
          ] do
        reply = ctx.beta |> request(body) |> Gateway.call([])
        assert reply.status == 400
        assert Jason.decode!(reply.resp_body)["error"]["code"] == "previous_response_not_found"
        refute_received {:upstream, _, _}
      end
    end

    @tag :regression
    test "before the first of several candidates", ctx do
      %{response: id} = create(ctx.alpha)

      assert_not_found(
        ctx.beta,
        %{"model" => "failover-model", "previous_response_id" => id},
        400,
        id
      )
    end

    @tag :regression
    test "and the decision holds the reason the client was not given", ctx do
      %{response: id} = create(ctx.alpha)
      reply = post(ctx.beta, %{"previous_response_id" => id})
      refute reply.resp_body =~ "project"

      row = row(reply)
      assert row.status == "gateway_error"
      assert row.http_status == 400

      assert row.routing_decision["feature_values"]["stored_response_refusal"] == %{
               "reason" => "other_project",
               "reference" => "previous_response_id"
             }

      assert {"Stored response",
              "refused: previous_response_id names state another project created"} in RoutingVerdict.fields(
               row.routing_decision
             )
    end
  end

  describe "everything else is relayed unchanged" do
    test "within a project, from another of its keys, and after rotation", ctx do
      ids = create(ctx.alpha)
      {:ok, _key, sibling} = sibling_key(ctx.alpha_key)
      {:ok, _key, rotated} = Keys.rotate_key(operator(), ctx.alpha_key.name, :current)
      Keys.warm_cache()

      for token <- [sibling, rotated] do
        assert_relayed(token, %{"previous_response_id" => ids.response})
        assert_relayed(token, %{"input" => [%{"type" => "item_reference", "id" => ids.message}]})
      end
    end

    test "for ids the record does not hold", ctx do
      assert_relayed(ctx.beta, %{"previous_response_id" => "resp_unknown"})
      assert_relayed(ctx.beta, %{"input" => [%{"id" => "msg_unknown"}]})
    end

    test "for another project's history sent without its ids", ctx do
      create(ctx.alpha)
      assert_relayed(ctx.beta, %{"input" => [%{"role" => "assistant", "content" => "Hello"}]})
    end

    test "for replies that were not stored, or not on a credential Ixway holds", ctx do
      for overrides <- [
            %{"store" => false},
            %{"model" => "passthrough-model"},
            %{"model" => "keyless-model"}
          ],
          stream <- [false, true] do
        # The reply asserted below is itself recorded, once it settles.
        Observe.sync()
        StoredResponses.reset()
        ids = create(ctx.alpha, Map.put(overrides, "stream", stream))
        assert StoredResponses.size() == 0
        assert_relayed(ctx.beta, %{"previous_response_id" => ids.response})
      end
    end

    test "a route that could never continue it gives its usual answer", ctx do
      %{response: id} = create(ctx.alpha)
      foreign = post(ctx.beta, %{"model" => "chat-model", "previous_response_id" => id})
      unknown = post(ctx.beta, %{"model" => "chat-model", "previous_response_id" => "resp_x"})

      assert foreign.status == 404
      assert foreign.resp_body == unknown.resp_body
      refute_received {:upstream, _, _}
    end
  end

  # Sent back without what the provider would need to do without its store.
  defp sent_by_id(id) do
    [
      %{
        "type" => "reasoning",
        "id" => id,
        "summary" => [%{"type" => "summary_text", "text" => "Short."}]
      },
      %{"type" => "web_search_call", "id" => id, "status" => "completed"}
    ]
  end

  describe "a target that would not look the ids up" do
    @tag :regression
    test "is sent another project's items as it is sent any others", ctx do
      ids = create(ctx.alpha)

      for model <- ["chat-model", "keyless-model", "passthrough-model"],
          item <- sent_by_id(ids.reasoning) do
        input = [item, %{"role" => "user", "content" => "Go on"}]
        assert post(ctx.beta, %{"model" => model, "input" => input}).status == 200
        assert_receive {:upstream, _path, _body}
      end

      for item <- sent_by_id(ids.reasoning),
          do: assert_not_found(ctx.beta, %{"input" => [item]}, 404, ids.reasoning)
    end

    @tag :regression
    test "does not open the way to a fallback that would", ctx do
      ids = create(ctx.alpha)
      user = %{"role" => "user", "content" => "Go on"}

      for item <- sent_by_id(ids.reasoning) do
        fields = %{"model" => "ixway/late-native", "input" => [item, user]}
        reply = post(ctx.beta, fields)
        assert reply.status == 503
        refute reply.resp_body =~ "project"
        assert_receive {:upstream, "/v1/chat/completions", _body}
        refute_received {:upstream, "/v1/responses", _body}

        assert %{"kind" => "skipped", "reason" => "stored_state_not_owned"} =
                 List.last(row(reply).routing_decision["attempts"])["outcome"]

        assert post(ctx.alpha, fields).status == 200
        assert_receive {:upstream, "/v1/chat/completions", _body}
        assert_receive {:upstream, "/v1/responses", _body}
      end
    end
  end

  test "every id is looked up, however many a request names", ctx do
    %{message: theirs} = create(ctx.alpha)
    items = for n <- 1..10_001, do: %{"type" => "item_reference", "id" => "msg_unknown_#{n}"}

    assert_relayed(ctx.beta, %{"input" => items})
    assert_not_found(ctx.beta, %{"input" => items ++ [%{"id" => theirs}]}, 404, theirs)
  end

  describe "a reply that says it was not stored" do
    # Such servers issue the same item ids to everyone.
    @tag :regression
    test "does not make one project's history another's", ctx do
      message = %{"id" => "msg_reused", "role" => "assistant", "content" => "Hello."}

      for stream <- [false, true], load <- [&StoredResponseLoader.load/0, &load_recent/0] do
        fields = %{"model" => "stateless-model", "stream" => stream}
        reply = post(ctx.alpha, fields)
        assert reply.resp_body =~ "msg_reused"
        assert_receive {:upstream, "/v1/responses", _body}

        assert row(reply).routing_decision["feature_values"]["responses_store"] == false
        assert StoredResponses.size() == 0
        assert load.() == 0
        assert_relayed(ctx.beta, Map.put(fields, "input", [message]))
        Observe.sync()
      end
    end

    test "is told apart from one that only mentions it", ctx do
      text = ~s(Set "store":false or {"store": false}.)
      %{response: id} = create(ctx.alpha, %{"metadata" => %{"store" => false}, "say" => text})
      assert_not_found(ctx.beta, %{"previous_response_id" => id}, 400, id)
    end
  end

  test "a reply's id is its own, wherever the provider puts it" do
    id = &StoredOwnership.reply_id/2
    assert id.(false, ~s({"id":"resp_1","previous_response_id":"resp_0"})) == "resp_1"

    assert id.(
             false,
             ~s({"error":null,"usage":{"id":"x"},"previous_response_id":"resp_0","id":"resp_1"})
           ) ==
             "resp_1"

    created = ~s({"type":"response.created","sequence_number":0,"response":{"id":"resp_1","obj)
    assert id.(true, ": ping\n\nevent: response.created\ndata: " <> created) == "resp_1"

    # Never another id the bytes mention, and nothing when they end too early.
    assert id.(true, ~s(data: {"response":{"previous_response_id":"resp_0"})) == nil
    assert id.(true, ~s(data: {"type":"error","error":{"id":"resp_0"}})) == nil
    assert id.(false, ~s({"object":"response","id":"resp_)) == nil
    assert id.(true, nil) == nil
  end

  describe "filled from the ledger" do
    @tag :regression
    test "a node that starts, or one that did not serve the reply, refuses it too", ctx do
      ids = create(ctx.alpha)

      for load <- [&StoredResponseLoader.load/0, &load_recent/0] do
        StoredResponses.reset()
        assert_relayed(ctx.beta, %{"previous_response_id" => ids.response})
        StoredResponses.reset()

        assert load.() == 3
        assert_not_found(ctx.beta, %{"previous_response_id" => ids.response}, 400, ids.response)
        assert_not_found(ctx.beta, %{"input" => [%{"id" => ids.message}]}, 404, ids.message)
        assert_relayed(ctx.alpha, %{"previous_response_id" => ids.response})
        Observe.sync()
        Repo.delete_all(from r in RequestRecord, where: r.served_response_id != ^ids.response)
      end
    end

    test "the periodic message loads, and loads again, without a restart", ctx do
      %{response: id} = create(ctx.alpha)
      state = %{since: nil, full_at: nil, load: &StoredResponseLoader.load/1}

      StoredResponses.reset()
      {:noreply, state} = StoredResponseLoader.handle_info(:refresh, state)
      assert_not_found(ctx.beta, %{"previous_response_id" => id}, 400, id)

      StoredResponses.reset()
      {:noreply, again} = StoredResponseLoader.handle_info(:refresh, state)
      assert again.full_at == state.full_at
      assert_not_found(ctx.beta, %{"previous_response_id" => id}, 400, id)
    end

    @tag :regression
    test "recent replies still arrive while the full pass fails", ctx do
      %{response: id} = create(ctx.alpha)
      StoredResponses.reset()
      failing = fn _at -> raise DBConnection.ConnectionError, "timed out" end
      state = %{since: DateTime.utc_now(), full_at: nil, load: failing}

      {:noreply, state} = StoredResponseLoader.handle_info(:refresh, state)
      assert state.full_at == nil
      assert_not_found(ctx.beta, %{"previous_response_id" => id}, 400, id)
    end

    @tag :regression
    test "the whole window is read again when the record's owner restarts", ctx do
      %{response: id} = create(ctx.alpha)
      long_ago = DateTime.add(DateTime.utc_now(), -1, :day)

      Repo.update_all(from(r in RequestRecord, where: r.served_response_id == ^id),
        set: [requested_at: long_ago, completed_at: long_ago]
      )

      Application.put_env(:ixway, :warm_caches, true)
      on_exit(fn -> Application.put_env(:ixway, :warm_caches, false) end)

      owner = Process.whereis(StoredResponses)
      loader = Process.monitor(StoredResponseLoader)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^loader, :process, _object, _reason}

      assert eventually(fn -> known?(id) end)
      # Leaves the ordinary, quiet loader behind for the next test.
      Application.put_env(:ixway, :warm_caches, false)
      Process.exit(Process.whereis(StoredResponseLoader), :kill)
    end

    test "replies the record leaves out stay out", ctx do
      create(ctx.alpha, %{"store" => false})
      create(ctx.alpha, %{"model" => "passthrough-model"})
      create(ctx.alpha, %{"model" => "keyless-model"})

      assert StoredResponseLoader.load() == 0
      assert load_recent() == 0
    end

    test "the newest rows win, and rows past the window are not read", ctx do
      [old, middle, new] = for _ <- 1..3, do: create(ctx.alpha).response
      age(old, 40)
      age(middle, 3)
      StoredResponses.reset()

      assert StoredResponseLoader.load() == 6
      refute known?(old)
      assert known?(middle) and known?(new)

      Application.put_env(:ixway, StoredResponses, max_ids: 3, window_days: 90)
      StoredResponses.reset()
      assert StoredResponseLoader.load() == 3
      assert known?(new)
      refute known?(middle)
    end
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end

  defp load_recent, do: StoredResponseLoader.load_recent(DateTime.utc_now())

  defp known?(id), do: StoredResponses.foreign([{:item, id}], <<0::128>>) != nil

  defp age(id, days) do
    at = DateTime.add(DateTime.utc_now(), -days, :day)

    Repo.update_all(from(r in RequestRecord, where: r.served_response_id == ^id),
      set: [requested_at: at]
    )
  end

  defp operator,
    do: Scope.for_user(AccountsFixtures.user_fixture(%{role: "operator"}))

  defp sibling_key(key),
    do: Keys.create_key(%{name: key.name <> "-two", project_id: key.project_id})

  # A stored reply, settled, and the ids it carried.
  defp create(token, overrides \\ %{}) do
    reply = post(token, overrides)
    assert reply.status == 200
    assert_receive {:upstream, "/v1/responses", _body}
    Observe.sync()
    [_, suffix] = Regex.run(~r/"resp_(\w+)"/, reply.resp_body)
    %{response: "resp_" <> suffix, message: "msg_" <> suffix, reasoning: "rs_" <> suffix}
  end

  defp assert_relayed(token, overrides) do
    assert post(token, overrides).status == 200
    assert_receive {:upstream, "/v1/responses", _body}
  end

  defp assert_not_found(token, overrides, status, id) do
    reply = post(token, overrides)
    assert reply.status == status

    expected =
      if status == 400,
        do: %{
          "message" => "Previous response with id '#{id}' not found.",
          "type" => "invalid_request_error",
          "param" => "previous_response_id",
          "code" => "previous_response_not_found"
        },
        else: %{
          "message" => "Item with id '#{id}' not found.",
          "type" => "invalid_request_error",
          "param" => "input",
          "code" => nil
        }

    assert Jason.decode!(reply.resp_body) == %{"error" => expected}
    refute_received {:upstream, _, _}
  end

  defp post(token, overrides) do
    body = Map.merge(%{"model" => "shared-model", "input" => "Go on"}, overrides)
    token |> request(Jason.encode!(body)) |> Gateway.call([])
  end

  defp request(token, body) do
    conn(:post, "/v1/responses", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer client-credential")
    |> put_req_header("x-ixway-key", token)
  end

  defp row(reply) do
    Observe.sync()
    [request_id] = get_resp_header(reply, "x-ixway-request-id")
    Repo.get!(RequestRecord, request_id)
  end

  defp respond(conn, %{"model" => "busy-model"}) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(503, ~s({"error":{"message":"server busy, please try again"}}))
  end

  defp respond(conn, body) do
    suffix = Integer.to_string(System.unique_integer([:positive]))

    response = %{
      "id" => "resp_" <> suffix,
      "object" => "response",
      "status" => "completed",
      "model" => body["model"],
      "output" => [
        %{"type" => "reasoning", "id" => "rs_" <> suffix, "summary" => []},
        %{
          "type" => "message",
          "id" => "msg_" <> suffix,
          "role" => "assistant",
          "content" => [%{"type" => "output_text", "text" => "Hello."}]
        }
      ],
      "usage" => %{"input_tokens" => 10, "output_tokens" => 1, "total_tokens" => 11}
    }

    response = if body["model"] == "stateless-model", do: stateless(response), else: response
    response = Map.merge(response, Map.take(body, ["metadata"]))

    response =
      if body["say"],
        do:
          put_in(response, ["output", Access.at(1), "content", Access.at(0), "text"], body["say"]),
        else: response

    if body["stream"] == true, do: stream(conn, response), else: json(conn, response)
  end

  defp stateless(response) do
    response
    |> Map.put("store", false)
    |> put_in(["output", Access.at(0), "id"], "rs_reused")
    |> put_in(["output", Access.at(1), "id"], "msg_reused")
  end

  defp json(conn, response) do
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))
  end

  defp stream(conn, response) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
    # The provider writes the id first in the response object.
    store = if response["store"] == false, do: ~s(,"store":false), else: ""
    created = ~s({"id":"#{response["id"]}","object":"response","status":"in_progress"#{store}})

    for {type, object} <- [
          {"response.created", created},
          {"response.in_progress", created},
          {"response.completed", Jason.encode!(response)}
        ],
        do: chunk(conn, ~s(event: #{type}\ndata: {"type":"#{type}","response":#{object}}\n\n))

    conn
  end
end
