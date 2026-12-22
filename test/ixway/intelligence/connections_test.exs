defmodule Ixway.Intelligence.ConnectionsTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Agents.{Inference, IntelligenceRoute}
  alias Ixway.Ask.Config
  alias Ixway.Gateway.{Backend, InFlight, Intent, InternalAuth, Keys, Registry, Router}
  alias Ixway.Intelligence.Connections
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}
  alias IxwayWeb.Plugs.Gateway

  setup do
    Ixway.GlobalState.isolate()
    original = Application.get_env(:ixway, Ixway.Gateway)
    upstream = Ixway.OpenAIStubProvider.start(notify: self())

    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    Registry.reload()

    on_exit(fn ->
      Observe.sync()

      for key <- [
            Connections.setting(),
            "ask.model",
            "ask.enabled",
            "extract.backend",
            "extract.model"
          ],
          do: :ets.delete(SettingsCache.table(), key)

      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    entry = %{
      "kind" => "same_host",
      "dialect" => "openai_chat",
      "model" => "llama-openai-ingress",
      "base_url" => upstream
    }

    %{entry: entry}
  end

  test "a dedicated connection serves its assigned feature on the ordinary metered gateway", %{
    entry: entry
  } do
    assert {:ok, _} = Settings.put(Connections.setting(), %{"workbench" => entry})
    selector = Connections.selector("workbench")
    assert selector == Connections.selector("workbench", entry)
    assert {:ok, target} = Connections.target(selector, "intelligence_check")
    assert target.model == entry["model"]
    assert Registry.backends() == []
    assert Registry.backend(target.backend) == :error
    assert {:ok, _} = Registry.dispatch_backend(target.backend)
    assert Connections.target(selector, "ask") == :error

    assert {:ok, _, client_token} = Keys.create_key(%{name: "observer-client"})
    assert {:ok, ask, ask_token} = Keys.create_key(%{name: "observer-ask", role: "ask"})
    assert {:ok, _, _} = Keys.create_key(%{name: "observer-extraction", role: "extraction"})
    Keys.warm_cache()

    assert {:ok, _} = Settings.put("ask.model", selector)
    assert {:ok, _} = Settings.put("ask.enabled", true)
    assert {:ok, _} = Config.resolve()
    public_headers = [{"x-ixway-key", client_token}]

    for model <- [selector, entry["model"], target.backend] do
      assert post(model, public_headers).status == 404
    end

    assert post(selector, [{"x-ixway-key", ask_token}]).status == 404
    assert post(selector, InternalAuth.headers("extraction")).status == 404
    assert post(selector, [{"x-ixway-internal-role", "ask"} | public_headers]).status == 404
    assert Router.route(selector, key_role: "ask") == {:error, :no_route}

    catalogue =
      conn(:get, "/v1/models") |> put_req_header("x-ixway-key", client_token) |> Gateway.call([])

    assert catalogue.status == 200
    refute catalogue.resp_body =~ "workbench"
    refute catalogue.resp_body =~ entry["model"]

    assert {:ok, _plan} = Router.route(selector, intelligence_role: "ask", key_role: "ask")
    assert {:ok, %{id: id}} = Keys.key_for_role("ask")
    assert id == ask.id
    response = post(selector, InternalAuth.headers("ask"))
    assert response.status == 200, response.resp_body
    assert get_resp_header(response, "x-ixway-resolved-model") == [entry["model"]]
    [id] = get_resp_header(response, "x-ixway-request-id")
    Observe.sync()
    record = Repo.get!(RequestRecord, id)
    assert record.virtual_key_id == ask.id
    assert record.backend_id == target.backend
    assert record.requested_model == selector
  end

  test "references pin the selected provider and do not follow edits", %{entry: entry} do
    source = %{"workbench" => entry}
    assert {:ok, _} = Settings.put(Connections.setting(), source)
    selector = Connections.selector("workbench")
    assert {:ok, _} = Settings.put("ask.model", selector)
    assert {:ok, _} = Connections.target(selector, "ask")

    assert {:ok, _} =
             Settings.put(
               Connections.setting(),
               put_in(source, ["workbench", "model"], "replacement")
             )

    refute Connections.selector("workbench") == selector
    assert :error = Connections.target(selector, "ask")
    assert :error = Registry.dispatch_backend(selector)
    assert :error = Connections.target(Connections.selector("workbench"), "ask")
  end

  test "private targets cannot enter an ordinary profile or even an explicit role request", %{
    entry: entry
  } do
    assert {:ok, _} = Settings.put(Connections.setting(), %{"private" => entry})
    private = Connections.selector("private")

    assert :ok =
             Registry.put_intent(%Intent{
               name: "try-private",
               capability: :light,
               targets: [%{backend: private, model: entry["model"]}]
             })

    assert {:error, _} = Router.route("try-private")

    assert {:error, _} =
             Router.route("try-private",
               intelligence_role: "intelligence_check",
               key_role: "intelligence_check"
             )
  end

  test "Lemieux uses concrete metadata and submits the bound selection for authorization", %{
    entry: entry
  } do
    source = Map.put(entry, "model", "gpt-4o-mini")
    assert {:ok, _} = Settings.put(Connections.setting(), %{"assistant" => source})
    selector = Connections.selector("assistant")
    assert {:ok, _} = Settings.put("ask.model", selector)
    assert {:ok, _, _} = Keys.create_key(%{name: "assistant", role: "ask"})
    Keys.warm_cache()

    owner = self()

    gateway = fn conn, _opts ->
      serviced = Gateway.call(conn, [])
      send(owner, {:gateway_completed, get_resp_header(serviced, "x-ixway-request-id")})
      serviced
    end

    pid = start_supervised!({Bandit, plug: gateway, port: 0, ip: {127, 0, 0, 1}}, id: :gateway)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    url = "http://127.0.0.1:#{port}/v1"
    headers = InternalAuth.headers("ask")
    {_, route} = IntelligenceRoute.new(selector, :openai, url, headers: headers)
    spec = "openai:gpt-4o-mini"

    assert {:ok, {wire, opts}} =
             IntelligenceRoute.target(route, %Lemieux.Request{model: spec},
               base_url: "https://other.invalid"
             )

    assert wire.id == "gpt-4o-mini"
    assert wire.provider_model_id == selector
    assert wire.limits.context > 0
    assert opts[:base_url] == url

    assert {:ok, %{request_id: id, model_id: "gpt-4o-mini", text: "Hello"}} =
             Inference.run("Be brief", "A synthetic check",
               model: selector,
               base_url: url,
               dialect: :openai,
               wire_protocol: "openai_chat",
               headers: headers
             )

    assert_receive {:openai_stub_hit, _, %{body: bytes, headers: outgoing}}
    assert Jason.decode!(bytes)["model"] == "gpt-4o-mini"
    refute Enum.any?(outgoing, fn {key, _} -> String.starts_with?(key, "x-ixway-internal-") end)
    # The client sees the terminal token before the server submits settlement.
    assert_receive {:gateway_completed, [^id]}, 5_000
    Observe.sync()
    assert Repo.get!(RequestRecord, id).requested_model == selector

    assert {:ok, _} = Settings.reset("ask.model")

    assert {:error, :authority_revoked} =
             IntelligenceRoute.target(route, %Lemieux.Request{model: spec}, [])
  end

  test "same engine shares capacity and an existing provider stays pinned when multiple serve the model",
       %{entry: entry} do
    first = %{
      id: "engine",
      dialect: :openai_chat,
      engine: :local,
      location: :local,
      resource_group: "workstation",
      models: [entry["model"]],
      base_url: entry["base_url"]
    }

    second = %{first | id: "peer", resource_group: "other", base_url: "http://127.0.0.1:1"}

    install = fn backends ->
      Application.put_env(:ixway, Ixway.Gateway, backends: backends, aliases: [], baseline: nil)
      Registry.reload()
    end

    install.([Map.put(first, :auth, :client_passthrough), second])

    assert {:error, _} =
             Connections.validate(%{
               "unusable" => %{
                 "kind" => "existing",
                 "backend" => first.id,
                 "model" => entry["model"]
               }
             })

    install.([first, second])
    assert {:error, _} = Connections.validate(%{"unlinked" => entry})
    private = Map.put(entry, "resource_group", "workstation")
    existing = %{"kind" => "existing", "backend" => "engine", "model" => entry["model"]}

    assert {:ok, _} =
             Settings.put(Connections.setting(), %{"reused" => existing, "dedicated" => private})

    reused = Connections.selector("reused")
    dedicated = Connections.selector("dedicated")
    assert {:ok, %{backend: "engine"}} = Connections.target(reused, "intelligence_check")
    assert {:ok, materialized} = Registry.dispatch_backend(dedicated)
    assert Backend.capacity_key(materialized) == "resource:workstation"

    assert Enum.sort(Registry.resource_members("resource:workstation")) ==
             Enum.sort([dedicated, "engine"])

    install.([%{first | base_url: "http://127.0.0.1:2"}, second])
    refute Connections.selector("reused") == reused
    assert :error = Connections.target(reused, "intelligence_check")
  end

  test "renaming an active engine or its resource cannot open a second capacity domain", %{
    entry: entry
  } do
    assert {:ok, _} = Settings.put(Connections.setting(), %{"first" => entry})
    old = Connections.selector("first")
    lease = InFlight.checkout(old)
    assert is_reference(lease)

    try do
      assert {:ok, _} = Settings.reset(Connections.setting())

      assert {:ok, _} =
               Settings.put(Connections.setting(), %{
                 "second" => Map.put(entry, "resource_group", "new-gpu")
               })

      new = Connections.selector("second")
      assert {:ok, %{lifecycle: :draining}} = Registry.dispatch_backend(new)

      assert {:error, _} =
               Router.route(new,
                 key_role: "intelligence_check",
                 intelligence_role: "intelligence_check"
               )

      Registry.refresh_catalogue()
      assert {:ok, %{lifecycle: :draining}} = Registry.dispatch_backend(new)
    after
      InFlight.checkin(lease)
    end

    Registry.refresh_catalogue()
    assert {:ok, %{lifecycle: :ready}} = Registry.dispatch_backend(Connections.selector("second"))
  end

  test "removing or resetting an assigned connection is refused until all references are cleared",
       %{entry: entry} do
    assert {:ok, _} = Settings.put(Connections.setting(), %{"local" => entry})
    assert {:ok, _} = Settings.put("ask.model", Connections.selector("local"))

    assert {:ok, _} =
             Settings.put(Connections.setting(), %{"local" => Map.put(entry, "model", "changed")})

    assert {:error, _} = Settings.put(Connections.setting(), %{})
    assert {:error, _} = Settings.reset(Connections.setting())
    assert {:ok, _} = Settings.reset("ask.model")
    assert {:ok, _} = Settings.reset(Connections.setting())
    assert is_nil(Connections.selector("local"))
  end

  test "rejects inline secrets, non-loopback plaintext vault credentials and secret-bearing addresses",
       %{entry: entry} do
    for overrides <- [
          %{"api_key" => "unsafe-inline-credential"},
          %{"base_url" => "https://remote.test:88888"},
          %{"secret" => "deployment.host"},
          %{"base_url" => "https://user:password@host.test"},
          %{"kind" => "hosted", "base_url" => "http://cloud.test"},
          %{"kind" => "network", "base_url" => "http://gpu.lan", "secret" => "studio"},
          %{"base_url" => "http://ixway-sidecar/v1?api_key=literal"}
        ] do
      assert {:error, _} = Connections.validate(%{"lab" => Map.merge(entry, overrides)})
    end

    assert {:ok, _} =
             Connections.validate(%{
               "lab" => Map.merge(entry, %{"kind" => "network", "base_url" => "http://gpu.lan"})
             })
  end

  defp post(selector, headers) do
    body = Jason.encode!(%{model: selector, messages: [%{role: "user", content: "test fixture"}]})

    conn =
      conn(:post, "/v1/chat/completions", body)
      |> put_req_header("content-type", "application/json")

    Enum.reduce(headers, conn, fn {k, v}, acc -> put_req_header(acc, k, v) end)
    |> Gateway.call([])
  end
end
