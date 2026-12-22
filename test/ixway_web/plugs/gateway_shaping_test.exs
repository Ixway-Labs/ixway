defmodule IxwayWeb.Plugs.GatewayShapingTest do
  @moduledoc """
  Shaping as the wire sees it: what reaches upstream, what the
  ledger records, and the two rules that keep enablement sticky — a
  generated-id session is never shaped, and `count_tokens` is never shaped.

  The unit suite under `test/ixway/shape/` pins `Ixway.Shape` on its own;
  this file pins the plug around it: the shaped body is the one forwarded,
  the client's bytes are the ones recorded as `request_body`, and the
  capture keeps the forwarded bytes beside them only when they differ.
  """

  # Application env, the registry and key ETS tables, the shaping memo and
  # the single chain writer — global state throughout.
  use Ixway.DataCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Ixway.Bench.StubProvider
  alias Ixway.Dialect.Json
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.LossyTestFamily
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, RawCapture, RequestRecord}
  alias Ixway.Operator.{SettingChange, Settings}
  alias Ixway.SessionFixture
  alias Ixway.Shape.{Cache, Marker, Originals, Sessions, Splicer}
  alias Ixway.ShapingSettings
  alias IxwayWeb.Plugs.{Gateway, Retrieval}

  @model "claude-shape-test-1"
  @session "shaping-session-#{System.unique_integer([:positive])}"

  setup do
    stub = StubProvider.start(notify: self())
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)
    original_shape = Application.get_env(:ixway, Ixway.Shape)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "stub",
          dialect: :anthropic,
          engine: :ollama,
          base_url: stub,
          auth: :none,
          models: ["claude-shape-test-1"],
          supports_count_tokens: true,
          priority: 10
        }
      ],
      aliases: [
        %{name: "shape-alias", targets: [%{backend: "stub", model: @model}]}
      ],
      baseline: nil,
      raw_capture: true,
      policies: [
        %{id: :shaped, source: :oss_default, shape: true},
        %{id: :holdout, source: :holdout, shape: false}
      ]
    )

    # These tests check the plug's shaping contract, not the 20ms production
    # deadline. A deadline kill on a busy runner forwards the client's bytes
    # unshaped.
    Application.put_env(:ixway, Ixway.Shape,
      families: [Ixway.ShapeTestFamily],
      deadline_ms: :timer.seconds(2)
    )

    Registry.reload()
    Cache.clear()
    Sessions.reset()
    ShapingSettings.enable()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)
      Application.put_env(:ixway, Ixway.Shape, original_shape)
      Registry.reload()
      Cache.clear()
      Sessions.reset()
      ShapingSettings.reset()
    end)

    # The arms are chosen by `x-ixway-policy`, which only an operator-flagged
    # key may switch.
    {:ok, _key, token} =
      Keys.create_key(%{
        name: "shape-#{System.unique_integer([:positive])}",
        policy_override: true
      })

    %{token: token}
  end

  # A request whose only tool_result carries runs of spaces the test family
  # collapses, plus a text block with the same runs that it must not touch.
  defp body(model \\ @model) do
    Jason.encode!(%{
      "model" => model,
      "max_tokens" => 64,
      "stream" => true,
      "messages" => [
        %{"role" => "user", "content" => "run    it"},
        %{
          "role" => "assistant",
          "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "bash", "input" => %{}}]
        },
        %{
          "role" => "user",
          "content" => [
            %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "a    b      c"},
            %{"type" => "text", "text" => "keep    these    spaces"}
          ]
        }
      ]
    })
  end

  defp post(token, path, body, headers) do
    conn =
      conn(:post, path, body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)

    headers
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
    |> Gateway.call([])
  end

  defp upstream_body do
    assert_receive {:stub_hit, _scenario, %{body: upstream}}
    upstream
  end

  defp settled_row do
    Observe.sync()
    Repo.one!(from r in RequestRecord, order_by: [desc: r.chain_seq], limit: 1)
  end

  defp shaped_headers, do: [{"x-ixway-policy", "shaped"}, {"x-ixway-session-id", @session}]

  describe "the shaped arm" do
    test "forwards the shaped body, records the client's, and keeps both on the capture",
         %{token: token} do
      client = body()
      conn = post(token, "/v1/messages", client, shaped_headers())
      assert conn.status == 200

      upstream = upstream_body()
      assert upstream != client

      # Exactly the tool_result changed: same span addresses, collapsed spaces
      # inside, every byte outside the span untouched.
      {:ok, [span_in]} = Splicer.scan(client)
      {:ok, [span_out]} = Splicer.scan(upstream)
      assert Splicer.slice(upstream, span_out) == ~s("a b c")
      assert binary_part(client, 0, span_in.start) == binary_part(upstream, 0, span_out.start)

      assert binary_part(
               client,
               span_in.start + span_in.len,
               byte_size(client) - span_in.start - span_in.len
             ) ==
               binary_part(
                 upstream,
                 span_out.start + span_out.len,
                 byte_size(upstream) - span_out.start - span_out.len
               )

      decoded = Jason.decode!(upstream)

      assert get_in(decoded, ["messages", Access.at(2), "content", Access.at(1), "text"]) ==
               "keep    these    spaces"

      # The response is still the stub's bytes, unshaped and unbuffered.
      assert conn.resp_body == StubProvider.happy_sse()

      row = settled_row()
      assert row.shape_arm == "shape"
      assert row.shape_outcome == "shaped"

      assert %{"blocks" => [block], "candidates" => 1} = row.shape_detail
      assert block["message_index"] == 2 and block["block_index"] == 0
      assert block["family"] == "test_squeeze"
      assert block["bytes_before"] > block["bytes_after"]

      # Identity and the prefix chain hash the client's bytes; the wire truth
      # rides beside them.
      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      assert CaptureBody.request_body(capture) == client
      assert CaptureBody.forwarded_body(capture) == upstream
    end

    test "an alias rewrite rides on top of the shaped body", %{token: token} do
      client = body("shape-alias")
      assert post(token, "/v1/messages", client, shaped_headers()).status == 200

      upstream = upstream_body()
      decoded = Jason.decode!(upstream)
      assert decoded["model"] == @model

      assert get_in(decoded, ["messages", Access.at(2), "content", Access.at(0), "content"]) ==
               "a b c"

      assert settled_row().shape_outcome == "shaped"
    end

    test "a block nothing shrinks is forwarded byte-identical with the arm recorded",
         %{token: token} do
      client = String.replace(body(), "a    b      c", "already tight")
      assert post(token, "/v1/messages", client, shaped_headers()).status == 200

      assert upstream_body() == client

      row = settled_row()
      assert row.shape_arm == "shape"
      assert row.shape_outcome == "unchanged"

      capture = Repo.one!(from c in RawCapture, where: c.gateway_request_id == ^row.id)
      assert CaptureBody.request_body(capture) == client
      assert CaptureBody.forwarded_body(capture) == nil
    end

    test "the same blocks forward byte-identically turn after turn with the memo cleared between",
         %{token: token} do
      # A subagent chain re-sends its tool_results
      # on every turn. Shaped through the real plug with a fixed session, with
      # the verdict memo emptied between turns, the replacement for a given
      # original block must not depend on which turn carried it.
      raws = SessionFixture.raw_requests("cc-2.1.332-subagent-compaction")

      forwarded =
        for seq <- [6, 7, 8, 9] do
          {^seq, raw} = List.keyfind(raws, seq, 0)
          {:ok, client} = Json.replace_top_level_string(raw, "model", @model)
          Cache.clear()
          assert post(token, "/v1/messages", client, shaped_headers()).status == 200
          upstream = upstream_body()
          row = settled_row()
          assert row.shape_outcome in ["shaped", "unchanged"], "turn #{seq}: #{row.shape_outcome}"
          {:ok, spans_in} = Splicer.scan(client)
          {:ok, spans_out} = Splicer.scan(upstream)
          assert length(spans_in) == length(spans_out)

          Enum.zip_with(spans_in, spans_out, fn i, o ->
            {Splicer.slice(client, i), Splicer.slice(upstream, o)}
          end)
        end

      by_original =
        forwarded
        |> List.flatten()
        |> Enum.group_by(fn {original, _replacement} -> original end, fn {_o, r} -> r end)

      resent =
        Enum.filter(by_original, fn {_original, replacements} -> length(replacements) > 1 end)

      assert resent != [],
             "the fixture chain must re-send at least one block for this to mean anything"

      for {_original, replacements} <- resent do
        assert Enum.uniq(replacements) |> length() == 1
      end

      changed = Enum.count(List.flatten(forwarded), fn {o, r} -> o != r end)
      assert changed > 0, "nothing was shaped, so determinism was not exercised"
    end
  end

  describe "operator flips honour stickiness" do
    test "off applies at once and busts once; on and an allowlist change wait for the next session",
         %{token: token} do
      # Through the real store, not the environment: the change row is what
      # an auditor reads, and the cache must follow it. The setup's
      # environment switch has to go first, or it would pin the store.
      ShapingSettings.reset()
      {:ok, _setting} = Settings.put("shaping.enabled", true, nil, "test")

      live = "live-#{System.unique_integer([:positive])}"
      headers = fn session -> [{"x-ixway-session-id", session}] end

      # A live shaped session...
      assert post(token, "/v1/messages", body(), headers.(live)).status == 200
      assert upstream_body() != body()

      # ...off is the kill switch: its very next request goes up unshaped.
      {:ok, _setting} = Settings.put("shaping.enabled", false, nil, "test")
      assert post(token, "/v1/messages", body(), headers.(live)).status == 200
      assert upstream_body() == body()
      assert settled_row().shape_arm == "passthrough"

      # A session that starts while off is decided passthrough, and keeps
      # that when shaping comes back: on reaches only later sessions.
      started_while_off = "off-#{System.unique_integer([:positive])}"
      assert post(token, "/v1/messages", body(), headers.(started_while_off)).status == 200
      assert upstream_body() == body()

      {:ok, _setting} = Settings.put("shaping.enabled", true, nil, "test")
      assert post(token, "/v1/messages", body(), headers.(started_while_off)).status == 200
      assert upstream_body() == body()

      started_after = "after-#{System.unique_integer([:positive])}"
      assert post(token, "/v1/messages", body(), headers.(started_after)).status == 200
      assert upstream_body() != body()

      # The allowlist: emptying it leaves the live session's families alone
      # and reaches the next session.
      {:ok, _setting} = Settings.put("shaping.families", [], nil, "test")
      assert post(token, "/v1/messages", body(), headers.(started_after)).status == 200
      assert upstream_body() != body()

      later = "later-#{System.unique_integer([:positive])}"
      assert post(token, "/v1/messages", body(), headers.(later)).status == 200
      assert upstream_body() == body()

      row = settled_row()
      assert row.shape_arm == "shape"
      assert row.shape_outcome == "unchanged"

      # Every flip is on the record, under a source. Compared as a multiset:
      # the change row's timestamp is second-grained and these four land in
      # the same second.
      changes =
        Repo.all(
          from c in SettingChange,
            where: like(c.setting_key, "shaping.%"),
            select: {c.setting_key, c.new_value, c.source}
        )

      assert Enum.sort(changes) ==
               Enum.sort([
                 {"shaping.families", %{"value" => []}, "test"},
                 {"shaping.enabled", %{"value" => true}, "test"},
                 {"shaping.enabled", %{"value" => false}, "test"},
                 {"shaping.enabled", %{"value" => true}, "test"}
               ])
    end
  end

  describe "a lossy family through the plug and back through /mcp" do
    setup do
      Application.put_env(:ixway, Ixway.Shape,
        families: [LossyTestFamily],
        deadline_ms: :timer.seconds(2)
      )

      System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
      Originals.reset()
      LossyTestFamily.misbehave(nil)

      on_exit(fn ->
        System.delete_env("IXWAY_SHAPING_RETRIEVAL")
        Originals.reset()
        LossyTestFamily.misbehave(nil)
      end)

      {:ok, _other, other_token} =
        Keys.create_key(%{name: "other-#{System.unique_integer([:positive])}"})

      %{other_token: other_token}
    end

    defp lossy_body do
      dropped = Enum.map_join(1..30, "\n", &"output line #{&1} that the model may want back")

      Jason.encode!(%{
        "model" => @model,
        "max_tokens" => 64,
        "stream" => true,
        "messages" => [
          %{"role" => "user", "content" => "run it"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "bash", "input" => %{}}]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "t1", "content" => "head\n" <> dropped}
            ]
          }
        ]
      })
    end

    defp retrieve(token, marker) do
      body =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 7,
          "method" => "tools/call",
          "params" => %{"name" => "ixway_retrieve", "arguments" => %{"marker" => marker}}
        })

      conn(:post, "/mcp", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> Retrieval.call([])
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()
    end

    test "the marker goes upstream, the ledger records it, and the same key redeems it",
         %{token: token, other_token: other_token} do
      client = lossy_body()
      assert post(token, "/v1/messages", client, shaped_headers()).status == 200

      upstream = upstream_body()
      assert upstream != client
      [marker] = Marker.scan(upstream)
      assert Marker.scan(client) == []

      # The ledger carries the marker with the block, so `mix ixway.audit`
      # and the savings views can tie a retrieval back to what was shaped.
      row = settled_row()
      assert row.shape_outcome == "shaped"

      assert %{"blocks" => [%{"family" => "test_lossy", "markers" => [^marker]}]} =
               row.shape_detail

      # Redeemed through the channel by the key that sent the request: the
      # exact dropped bytes. Another key reads it as unknown.
      {:ok, [span]} = Splicer.scan(client)
      original = client |> Splicer.slice(span) |> Jason.decode!()
      [_head, dropped] = String.split(original, "\n", parts: 2)

      assert %{"result" => %{"isError" => false, "content" => [%{"text" => ^dropped}]}} =
               retrieve(token, marker)

      assert %{"result" => %{"isError" => true}} = retrieve(other_token, marker)
    end

    test "a lossy result with no redeemable marker never reaches upstream", %{token: token} do
      LossyTestFamily.misbehave(:unmarked)
      client = lossy_body()
      assert post(token, "/v1/messages", client, shaped_headers()).status == 200
      assert upstream_body() == client
      assert settled_row().shape_outcome == "unchanged"
    end
  end

  describe "what is never shaped" do
    test "a generated-id session passes through untouched even when the policy asks", %{
      token: token
    } do
      client = body()
      assert post(token, "/v1/messages", client, [{"x-ixway-policy", "shaped"}]).status == 200

      assert upstream_body() == client

      row = settled_row()
      assert row.session_source == "generated"
      assert row.shape_arm == "passthrough"
      assert row.shape_outcome == "passthrough"
    end

    test "a session under a shape: false policy — a holdout — passes through untouched",
         %{token: token} do
      client = body()

      assert post(token, "/v1/messages", client, [
               {"x-ixway-policy", "holdout"},
               {"x-ixway-session-id", @session}
             ]).status == 200

      assert upstream_body() == client
      assert settled_row().shape_arm == "passthrough"
    end

    test "an ordinary key's header cannot opt its session out into the holdout" do
      {:ok, _key, ordinary} =
        Keys.create_key(%{name: "shape-ordinary-#{System.unique_integer([:positive])}"})

      conn =
        post(ordinary, "/v1/messages", body(), [
          {"x-ixway-policy", "holdout"},
          {"x-ixway-session-id", @session}
        ])

      assert conn.status == 200
      refute get_resp_header(conn, "x-ixway-policy") == ["holdout"]
      _upstream = upstream_body()
      assert settled_row().shape_arm == "shape"
    end

    test "count_tokens is passthrough on a shaped session, so the estimate matches the real call",
         %{token: token} do
      client = body() |> Jason.decode!() |> Map.delete("stream") |> Jason.encode!()

      conn =
        post(token, "/v1/messages/count_tokens", client, [
          {"x-stub-scenario", "count-tokens"} | shaped_headers()
        ])

      assert conn.status == 200
      assert upstream_body() == client

      row = settled_row()
      assert row.shape_arm == "passthrough"
    end
  end

  describe "a shaping environment variable the setting cannot read" do
    # `IXWAY_SHAPING=1` used to raise out of `Ixway.Operator.Settings.parse/2`,
    # through `Ixway.Shape.enabled?/0`, and out of this plug — a 500 on every
    # proxied request, not only the shapeable ones, from a one-character
    # configuration slip. The environment layer is total now: it loses, the
    # layer below it applies, and the mistake is named on `/settings`.
    setup do
      on_exit(fn -> System.delete_env("IXWAY_SHAPING") end)
      :ok
    end

    # The parser reads 1/0, yes/no, on/off and any casing of true/false;
    # these are spellings it cannot read.
    for value <- ~w(2 maybe enabled ok) do
      test "IXWAY_SHAPING=#{value} still serves the request, unshaped", %{token: token} do
        System.put_env("IXWAY_SHAPING", unquote(value))

        conn = post(token, "/v1/messages", body(), shaped_headers())

        assert conn.status == 200
        refute Ixway.Shape.enabled?()
        assert upstream_body() == body()
      end
    end

    test "and the resolution names the variable so a surface can show it" do
      System.put_env("IXWAY_SHAPING", "2")

      assert {:ok, %{invalid: %{env: "IXWAY_SHAPING", raw: "2"}}} =
               Settings.resolve("shaping.enabled")
    end

    test "a malformed family allowlist reads exactly as if the variable were unset",
         %{token: token} do
      # The semantic, stated once here because it is a decision and not an
      # accident: a variable the setting cannot read removes ITSELF from the
      # running and the layers below it resolve normally. It does not force
      # the setting to its zero value. That is what keeps a *stored* setting
      # from being silently discarded by an unrelated typo in the
      # environment, and it is why `source` still names the layer that
      # supplied the value.
      #
      # For this setting the layer below is the compiled default, which the
      # shipped `config/config.exs` leaves empty — so on a real deployment a
      # typo shapes nothing. Here the test harness configures a default, so a
      # typo shapes with it, and that is the behaviour being pinned.
      System.put_env("IXWAY_SHAPING_FAMILIES", "log,no_such_family")
      on_exit(fn -> System.delete_env("IXWAY_SHAPING_FAMILIES") end)

      conn = post(token, "/v1/messages", body(), shaped_headers())
      assert conn.status == 200
      with_typo = upstream_body()

      assert {:ok, %{invalid: %{reason: reason}}} = Settings.resolve("shaping.families")
      assert reason =~ "no_such_family"

      System.delete_env("IXWAY_SHAPING_FAMILIES")
      Sessions.reset()
      Cache.clear()

      assert post(token, "/v1/messages", body(), shaped_headers()).status == 200
      assert upstream_body() == with_typo
    end
  end
end
