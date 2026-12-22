defmodule Ixway.Demo.Observed.GateTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.Observed.{Budget, Gate, Journal, Rehearsal}

  defmodule Upstream do
    @behaviour Plug
    def init(opts), do: opts

    def call(%{request_path: "/v1/models"} = conn, _) do
      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, "<script>unexpected upstream HTML</script>")
    end

    def call(conn, _) do
      conn
      |> Plug.Conn.put_resp_header("x-ixway-request-id", "retained-request")
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        if(conn.method == "GET", do: 200, else: 500),
        ~s({"actual":"upstream"})
      )
    end
  end

  @identity %{lane: "workload"}
  defp config, do: %{models: %{"workload" => "allowed"}, limits: Rehearsal.limits()}

  defp body,
    do: %{
      "model" => "allowed",
      "max_tokens" => 4096,
      "messages" => [%{"role" => "user", "content" => "work"}]
    }

  test "fixed model and single bounded completion are a closed billing surface" do
    assert :ok = Gate.body_allowed(body(), config(), @identity)

    cache_hint = "lemieux-" <> String.duplicate("a", 32)

    assert :ok =
             Gate.body_allowed(
               Map.put(body(), "prompt_cache_key", cache_hint),
               config(),
               @identity
             )

    for change <- [
          %{"prompt_cache_key" => "arbitrary"},
          %{"prompt_cache_key" => nil},
          %{"prompt_cache_retention" => "24h"},
          %{"max_completion_tokens" => 100_000},
          %{"max_tokens" => 4097},
          %{"max_tokens" => nil},
          %{"model" => "other"},
          %{"n" => 2},
          %{"tools" => [%{"type" => "web_search"}]}
        ] do
      assert {:error, _} = Gate.body_allowed(Map.merge(body(), change), config(), @identity)
    end
  end

  test "malformed and multimodal content cannot bypass byte-priced text bounds" do
    for content <- [[1], [%{"type" => "image_url", "image_url" => %{}}], 42] do
      value = put_in(body(), ["messages"], [%{"content" => content}])
      assert {:error, :text_only} = Gate.body_allowed(value, config(), @identity)
    end

    assert {:error, _} = Gate.body_allowed(Map.put(body(), "tools", [1]), config(), @identity)
    assert {:error, _} = Gate.body_allowed(42, config(), @identity)
  end

  test "socket discovery is uncharged; forwarded failures keep their reservation and receipt" do
    root = Path.join(System.tmp_dir!(), "observed-gate-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    journal = start_supervised!({Journal, root: root})
    :ok = Budget.configure(journal, Rehearsal.limits())
    upstream = listener(Upstream)

    endpoint =
      listener(
        {Gate,
         [
           gateway: upstream,
           journal: journal,
           tokens: %{"test-token" => %{lane: "workload", jobs: ["H01"]}},
           models: config().models,
           limits: Rehearsal.limits()
         ]}
      )

    assert %{status: 200, body: %{"actual" => "upstream"}} =
             Req.get!(endpoint <> "/.well-known/ixway", retry: false)

    assert Journal.snapshot(journal)["budget"]["reservations"] == []

    opaque =
      Req.get!(endpoint <> "/v1/models",
        headers: [{"authorization", "Bearer test-token"}],
        retry: false
      )

    assert opaque.headers["content-type"] == ["application/octet-stream; charset=utf-8"]
    assert opaque.headers["x-content-type-options"] == ["nosniff"]
    assert opaque.body == "<script>unexpected upstream HTML</script>"

    response =
      Req.post!(endpoint <> "/v1/chat/completions",
        headers: [{"authorization", "Bearer test-token"}, {"x-ixway-workflow", "H01"}],
        json: body(),
        retry: false
      )

    assert response.status == 500
    assert response.body == %{"actual" => "upstream"}
    assert [reservation] = Journal.snapshot(journal)["budget"]["reservations"]
    assert reservation["microdollars"] == Rehearsal.limits()["request_microdollars"]

    assert reservation["receipt"] == %{
             "gateway_request_id" => "retained-request",
             "http_status" => 500
           }
  end

  defp listener(plug) do
    pid =
      start_supervised!(
        Supervisor.child_spec({Bandit, plug: plug, ip: {127, 0, 0, 1}, port: 0}, id: make_ref())
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
