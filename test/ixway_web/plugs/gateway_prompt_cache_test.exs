defmodule IxwayWeb.Plugs.GatewayPromptCacheTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.PromptCache
  alias Ixway.PromptCache.Sessions
  alias IxwayWeb.Plugs.Gateway

  setup do
    stub = StubProvider.start(notify: self(), always: "happy-json")
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    prompt_cache = Application.get_env(:ixway, PromptCache)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "prompt-cache-stub",
          dialect: :anthropic,
          engine: :cloud,
          base_url: stub,
          auth: :none,
          models: ["claude-prompt-cache-test"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      intent_mappings: [],
      baseline: nil,
      raw_capture: true
    )

    Application.put_env(:ixway, PromptCache,
      enabled: true,
      evidence_override: true,
      provider_limit: 4
    )

    Registry.reload()
    Sessions.reset()

    on_exit(fn ->
      Observe.sync()
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Application.put_env(:ixway, PromptCache, prompt_cache)
      Registry.reload()
      Sessions.reset()
    end)

    :ok
  end

  test "static marker placement reaches passthrough wire bytes and settles separately" do
    name = "prompt-cache-key-#{System.unique_integer([:positive])}"
    {:ok, _key, token} = Keys.create_key(%{name: name})
    session = "prompt-cache-session-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => "claude-prompt-cache-test",
        "max_tokens" => 32,
        "stream" => false,
        "tools" => [%{"name" => "lookup", "description" => "lookup"}],
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200
    assert_receive {:stub_hit, "happy-json", %{body: forwarded}}

    assert get_in(Jason.decode!(forwarded), ["tools", Access.at(0), "cache_control"]) == %{
             "type" => "ephemeral"
           }

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.prompt_cache_arm == "discipline"
    assert row.prompt_cache_outcome == "marked"
    assert row.prompt_cache_detail["markers_after"] == 1
  end

  test "explicit OpenAI write decision reaches the native Responses wire and ledger" do
    upstream = StubProvider.start(notify: self(), always: "echo")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "prompt-cache-openai-stub",
          provider: :openai,
          dialect: :responses,
          engine: :cloud,
          base_url: upstream,
          auth: :none,
          models: ["gpt-6"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      declared_capabilities: [],
      intent_mappings: [],
      baseline: nil,
      raw_capture: true
    )

    Registry.reload()
    previous = System.get_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED")
    System.put_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED", "true")

    on_exit(fn ->
      if previous,
        do: System.put_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED", previous),
        else: System.delete_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED")
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "prompt-cache-openai-#{System.unique_integer([:positive])}"})

    session = "prompt-cache-openai-session-#{System.unique_integer([:positive])}"
    stable = String.duplicate("stable instruction with reference material ", 130)

    body =
      Jason.encode!(%{
        "model" => "gpt-6",
        "input" => [
          %{"role" => "developer", "content" => [%{"type" => "input_text", "text" => stable}]},
          %{"role" => "user", "content" => "current task"}
        ]
      })

    conn =
      conn(:post, "/v1/responses", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200
    assert_receive {:stub_hit, "echo", %{body: forwarded}}
    decoded = Jason.decode!(forwarded)
    assert decoded["prompt_cache_options"] == %{"mode" => "explicit"}

    assert get_in(decoded, [
             "input",
             Access.at(0),
             "content",
             Access.at(0),
             "prompt_cache_breakpoint"
           ]) ==
             %{"mode" => "explicit"}

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.prompt_cache_arm == "discipline"
    assert row.prompt_cache_outcome == "explicit_marked"
    assert row.prompt_cache_detail["markers_after"] == 1
    assert row.prompt_cache_detail["reason"] == "long_developer_prefix"
    assert row.prompt_cache_detail["classifier_revision"] == "stable-developer-prefix@1"
  end
end
