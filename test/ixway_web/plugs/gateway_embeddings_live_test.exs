defmodule IxwayWeb.Plugs.GatewayEmbeddingsLiveTest do
  @moduledoc """
  `POST /v1/embeddings` against a real Ollama (ADR-0293). Excluded by default;
  fixtures in `GatewayEmbeddingsTest` establish the wire shape, and only this
  establishes that a real OpenAI-compatible server answers it.

      LIVE_OLLAMA_URL=http://localhost:11434 \\
      LIVE_OLLAMA_EMBED_MODEL=nomic-embed-text \\
      MIX_ENV=test mix test --only live_provider \\
        test/ixway_web/plugs/gateway_embeddings_live_test.exs

  The model must already be pulled and report the `embedding` capability;
  the test neither pulls nor removes models.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @moduletag :live_provider
  @moduletag timeout: 120_000

  setup do
    base_url = System.get_env("LIVE_OLLAMA_URL")
    model = System.get_env("LIVE_OLLAMA_EMBED_MODEL", "nomic-embed-text")
    assert is_binary(base_url) and base_url != "", "set LIVE_OLLAMA_URL"

    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "live-ollama",
          dialect: :openai_chat,
          engine: :ollama,
          base_url: base_url,
          auth: :none,
          models: [model],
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

    {:ok, _key, token} =
      Keys.create_key(%{name: "live-embed-#{System.unique_integer([:positive])}"})

    %{token: token, model: model}
  end

  test "a real server embeds an array input and its usage settles", %{token: token, model: model} do
    session = "live-embed-#{System.unique_integer([:positive])}"
    body = Jason.encode!(%{"model" => model, "input" => ["first chunk", "second chunk"]})

    conn =
      conn(:post, "/v1/embeddings", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200, conn.resp_body
    decoded = Jason.decode!(conn.resp_body)
    assert [%{"embedding" => first}, %{"embedding" => second}] = decoded["data"]
    assert first != [] and length(first) == length(second)

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.ingress_dialect == "openai_embeddings"
    assert row.backend_id == "live-ollama"

    # Whatever the server reported, and nothing it did not.
    case decoded["usage"] do
      %{"prompt_tokens" => tokens} when is_integer(tokens) ->
        assert row.usage["input_tokens"] == tokens
        assert row.usage["output_tokens"] == 0

      _absent ->
        assert row.usage == nil
    end
  end
end
