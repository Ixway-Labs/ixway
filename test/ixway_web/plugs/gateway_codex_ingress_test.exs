defmodule IxwayWeb.Plugs.GatewayCodexIngressTest do
  @moduledoc """
  Codex CLI as a *third ingress dialect*, on the same terms the OpenAI
  ingress was added: routing, auth, budget, settlement and the observation
  plane run unchanged, and only the wire the client sees is different.

  Two things are genuinely new here rather than a third copy of the same
  proof:

    * **The body states none of the three sections the rest of the system
      reads.** Tools are two levels deep inside an `additional_tools` input
      item and the turns are `input` entries, so `Capability.required/1` and
      `Observe.Blocks.walk/1` both had to learn the projection. A request
      that routes correctly but records no blocks would look green
      everywhere except the flame tree.
    * **Session identity is asserted, not reconstructed.** Codex sends a
      stable `thread-id` on every turn, which is a stronger claim than
      ADR-0007's content-first chain gets from Claude Code.

  The request fixture is a synthetic, hand-authored body (see its README)
  carrying the `responses-lite` shape Codex emits, which differs from the
  documented Responses schema in exactly the ways that broke naive parsing.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.CodexStubProvider
  alias Ixway.Dialect.SSE
  alias Ixway.Gateway.{Capability, Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.Blocks
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @model "gpt-5-codex-stub"
  @fixture "test/support/fixtures/codex_wire/codex_turn2_request.json"

  setup do
    on_exit(fn -> Observe.sync() end)

    codex = CodexStubProvider.start(notify: self())
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "codex-backend",
          dialect: :responses,
          engine: :cloud,
          base_url: codex,
          auth: :none,
          models: [@model],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "codex-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp codex_fixture, do: @fixture |> File.read!() |> Jason.decode!()

  defp responses(token, model, opts \\ []) do
    body =
      codex_fixture()
      |> Map.put("model", model)
      |> Map.put("stream", Keyword.get(opts, :stream, false))
      |> Jason.encode!()

    conn = conn(:post, Keyword.get(opts, :path, "/v1/responses"), body)

    conn =
      case Keyword.get(opts, :thread) do
        nil -> conn
        thread -> put_req_header(conn, "thread-id", thread)
      end

    conn =
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {name, value}, c ->
        put_req_header(c, name, value)
      end)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("originator", "codex_exec")
    |> then(fn c ->
      if token, do: put_req_header(c, "authorization", "Bearer " <> token), else: c
    end)
    |> Gateway.call([])
  end

  defp settled(session_id) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session_id)
  end

  defp swap_backend_to(base_url) do
    config = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.update!(config, :backends, fn [backend] ->
        [Map.put(backend, :base_url, base_url)]
      end)
    )

    Registry.reload()
  end

  describe "routing" do
    test "serves /v1/responses and the bare and doubled forms", %{token: token} do
      for path <- ["/responses", "/v1/responses", "/v1/v1/responses"] do
        conn = responses(token, @model, path: path)
        assert conn.status == 200, "expected 200 for #{path}"
        assert Jason.decode!(conn.resp_body)["object"] == "response"
      end
    end

    test "relays a dialect-matched response byte-exact", %{token: token} do
      conn = responses(token, @model)

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["id"] == "resp_stub"
      assert body["output"] |> hd() |> get_in(["content"]) |> hd() |> Map.get("text") == "Hello"
    end

    test "forwards to the dialect's upstream path, unchanged", %{token: token} do
      responses(token, @model)
      assert_receive {:codex_stub_hit, _scenario, %{path: "/v1/responses"}}
    end

    test "streams a dialect-matched response and does not settle as interrupted", %{token: token} do
      thread = "codex-stream-#{System.unique_integer([:positive])}"
      conn = responses(token, @model, stream: true, thread: thread)

      assert conn.status == 200
      # Responses SSE uses named events, unlike Chat Completions' bare frames.
      assert conn.resp_body =~ "event: response.created"
      assert conn.resp_body =~ "event: response.completed"
      refute conn.resp_body =~ "data: [DONE]"
      # A completed stream is relayed byte-exact: no cut frame after it.
      refute conn.resp_body =~ "event: error"

      refute settled(thread).interrupted
    end

    test "relays a completed bare-CR event stream without appending an error", %{token: token} do
      swap_backend_to(CodexStubProvider.start(always: "bare-cr-stream"))

      thread = "codex-bare-cr-#{System.unique_integer([:positive])}"
      conn = responses(token, @model, stream: true, thread: thread)

      assert conn.status == 200
      assert conn.resp_body == IO.iodata_to_binary(CodexStubProvider.bare_cr_stream_chunks())

      record = settled(thread)
      refute record.interrupted
      assert record.usage["output_tokens"] == 40
    end
  end

  describe "settlement records what Codex actually spent" do
    test "usage lands with the OpenAI cache discriminator", %{token: token} do
      thread = "codex-usage-#{System.unique_integer([:positive])}"
      assert responses(token, @model, stream: true, thread: thread).status == 200

      record = settled(thread)

      # input_tokens INCLUDES the cached read on this dialect, so a settled
      # record that double-counted the cache would show 49000 here.
      assert record.usage["input_tokens"] == 25_000
      assert record.usage["output_tokens"] == 40
      assert record.usage["cache_read_tokens"] == 24_000
      assert record.usage["reasoning_tokens"] == 30
      assert record.usage["input_includes_cached"] == true

      # The provider's own object is kept verbatim alongside the normalized
      # one (ADR-0006), under the names Responses uses.
      assert record.usage_json["total_tokens"] == 25_040
    end

    @tag :regression
    test "a completed turn whose terminal frame is huge is not called interrupted", %{
      token: token
    } do
      # Regression from the first live `codex exec` through this gateway: the
      # real backend echoes the entire tool list back inside the
      # `response.completed` frame, so the terminator sits ~10KB from the end
      # of the body and a fixed-size tail sniff never sees it. The turn
      # settled as interrupted, which prices a normal completion as waste.
      swap_backend_to(CodexStubProvider.start(always: "fat-completion"))

      thread = "codex-fat-#{System.unique_integer([:positive])}"
      assert responses(token, @model, stream: true, thread: thread).status == 200

      record = settled(thread)
      refute record.interrupted
      assert record.usage["input_tokens"] == 25_000
    end

    @tag :regression
    test "a torn terminal event sends an in-band interruption and keeps usage unknown", %{
      token: token
    } do
      swap_backend_to(CodexStubProvider.start(always: "torn-terminal"))
      thread = "codex-torn-#{System.unique_integer([:positive])}"
      conn = responses(token, @model, stream: true, thread: thread)

      assert conn.status == 200

      assert %{event: "error", json: %{"error" => %{"message" => message}}} =
               conn.resp_body |> SSE.parse_json() |> List.last()

      assert message =~ "before its terminal event"
      record = settled(thread)
      assert record.interrupted
      assert record.usage == nil
    end

    test "an interrupted stream settles with unknown usage, not zeros", %{token: token} do
      swap_backend_to(CodexStubProvider.start(always: "interrupted-stream"))

      thread = "codex-cut-#{System.unique_integer([:positive])}"
      conn = responses(token, @model, stream: true, thread: thread)
      assert conn.status == 200

      # The client is told in-band that the stream was cut (ADR-0173): the
      # dialect's error event after the relayed frames, and no terminal
      # event. Without it a cut stream reads as a model that said nothing.
      assert conn.resp_body =~ "event: response.output_text.delta"
      assert conn.resp_body =~ "event: error\n"
      assert conn.resp_body =~ "before its terminal event"
      refute conn.resp_body =~ "event: response.completed"

      record = settled(thread)

      # NULL is preserved as NULL: a fabricated zero would settle as
      # a trusted $0 for a turn that really did consume tokens. The settled
      # copy is the upstream's bytes, so the cut frame is not in it.
      assert record.usage == nil
      assert record.interrupted
    end
  end

  describe "session identity" do
    test "the thread-id header is taken as the session, and marked as asserted", %{token: token} do
      thread = "codex-thread-#{System.unique_integer([:positive])}"
      conn = responses(token, @model, thread: thread)

      assert get_resp_header(conn, "x-ixway-session-id") == [thread]

      record = settled(thread)
      assert record.session_source == "client_header"
    end

    test "a spawned Codex agent joins the root's session under its own thread", %{token: token} do
      root = "codex-root-#{System.unique_integer([:positive])}"
      child = root <> "-child"
      grandchild = root <> "-grandchild"

      spawned = fn thread, parent ->
        responses(token, @model,
          thread: thread,
          headers: [
            {"session-id", root},
            {"x-openai-subagent", "collab_spawn"},
            {"x-codex-parent-thread-id", parent}
          ]
        )
      end

      assert responses(token, @model, thread: root, headers: [{"session-id", root}]).status == 200
      assert get_resp_header(spawned.(child, root), "x-ixway-session-id") == [root]
      assert spawned.(grandchild, child).status == 200

      Observe.sync()

      rows =
        Repo.all(
          from r in RequestRecord,
            where: r.session_id == ^root,
            select: {r.agent_id, r.parent_agent_id}
        )

      assert Enum.sort(rows) ==
               Enum.sort([{nil, nil}, {child, nil}, {grandchild, child}])

      refute Repo.exists?(from r in RequestRecord, where: r.session_id in ^[child, grandchild])
    end

    test "two turns on one thread settle onto the same session", %{token: token} do
      thread = "codex-multiturn-#{System.unique_integer([:positive])}"

      assert responses(token, @model, thread: thread).status == 200
      assert responses(token, @model, thread: thread).status == 200

      Observe.sync()

      assert Repo.aggregate(from(r in RequestRecord, where: r.session_id == ^thread), :count) == 2
    end
  end

  describe "errors speak the Responses envelope" do
    test "an unauthenticated request gets the OpenAI error envelope" do
      conn = responses(nil, @model)

      assert conn.status == 401
      body = Jason.decode!(conn.resp_body)
      assert %{"error" => %{"message" => _, "type" => _, "param" => nil, "code" => nil}} = body
      # Not the Anthropic envelope, which has a top-level "type" => "error".
      refute Map.has_key?(body, "type")
    end

    test "a model no backend serves is a 404 in that envelope", %{token: token} do
      conn = responses(token, "no-such-codex-model")

      assert conn.status == 404
      assert %{"error" => %{"type" => "not_found_error"}} = Jason.decode!(conn.resp_body)
    end
  end

  describe "the body's own vocabulary reaches the rest of the system" do
    test "tools nested inside additional_tools are seen as a tools requirement" do
      # Unflattened, a Codex turn reads as tool-free and would route happily
      # to a backend with no tool support at all.
      assert :tools in Capability.required(codex_fixture())
    end

    test "input items become hashed blocks, so a Codex thread has a prefix" do
      blocks = Blocks.walk(codex_fixture())

      refute blocks == []

      sections = blocks |> Enum.map(& &1.section) |> Enum.uniq()
      assert :tools in sections
      assert :system in sections
      assert :messages in sections

      # The developer instructions stay separate blocks rather than being
      # joined into one, so a turn that changes only the memory block keeps
      # the rest of the prefix intact.
      assert blocks |> Enum.filter(&(&1.section == :system)) |> length() >= 4
    end
  end
end
