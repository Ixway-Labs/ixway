defmodule IxwayWeb.Plugs.GatewayGeminiLiveTest do
  @moduledoc """
  Gemini API ingress against Google itself (ADR-0294). Excluded by default.
  `GatewayGeminiTest` replays recorded wire samples; only this shows that the
  real API accepts the relayed bytes and that the settled usage matches what
  Google reported.

      LIVE_GEMINI_API_KEY=... [LIVE_GEMINI_MODEL=gemini-3.8-flash] \\
      MIX_ENV=test mix test --only live_provider \\
        test/ixway_web/plugs/gateway_gemini_live_test.exs

  Each run spends a few hundred tokens on a flash model.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @moduletag :live_provider
  @moduletag timeout: 180_000

  @key_env "LIVE_GEMINI_API_KEY"

  setup do
    key = System.get_env(@key_env)
    assert is_binary(key) and key != "", "set #{@key_env}"
    model = System.get_env("LIVE_GEMINI_MODEL", "gemini-3.8-flash")

    on_exit(fn -> Observe.sync() end)
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "live-gemini",
          provider: :google,
          engine: :cloud,
          auth: {:google_api_key, {:env, @key_env}},
          models: [model],
          priority: 10
        }
      ],
      aliases: [%{name: "live-gemini-alias", targets: [%{backend: "live-gemini", model: model}]}],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} =
      Keys.create_key(%{name: "live-gemini-#{System.unique_integer([:positive])}"})

    %{token: token, model: model}
  end

  defp post(token, path, body, session) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-goog-api-key", token)
    |> put_req_header("x-ixway-session-id", session)
    |> Gateway.call([])
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end

  defp session, do: "live-gemini-#{System.unique_integer([:positive])}"

  defp prompt(text, extra \\ %{}) do
    Map.merge(
      %{
        "contents" => [%{"role" => "user", "parts" => [%{"text" => text}]}],
        "generationConfig" => %{"maxOutputTokens" => 256}
      },
      extra
    )
  end

  test "generateContent: Google answers the relayed bytes and its usage settles", %{
    token: token,
    model: model
  } do
    session = session()

    conn =
      post(
        token,
        "/v1beta/models/#{model}:generateContent",
        prompt("Say hi in one word."),
        session
      )

    assert conn.status == 200, conn.resp_body
    body = Jason.decode!(conn.resp_body)
    usage = body["usageMetadata"]

    row = settled(session)
    assert row.ingress_dialect == "gemini"
    assert row.egress_path == "passthrough"
    assert row.status == "ok"

    assert row.usage["input_tokens"] ==
             usage["promptTokenCount"] + (usage["toolUsePromptTokenCount"] || 0)

    assert row.usage["output_tokens"] ==
             usage["candidatesTokenCount"] + (usage["thoughtsTokenCount"] || 0)
  end

  test "SSE stream with ?key=, through an alias, ends on finishReason", %{token: token} do
    session = session()

    conn =
      conn(
        :post,
        "/v1beta/models/live-gemini-alias:streamGenerateContent?alt=sse&key=#{token}",
        Jason.encode!(prompt("Count from 1 to 5."))
      )
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    assert conn.status == 200, conn.resp_body
    assert conn.resp_body =~ "finishReason"

    row = settled(session)
    assert row.status == "ok"
    assert row.interrupted == false
    assert is_integer(row.usage["input_tokens"]) and is_integer(row.usage["output_tokens"])
  end

  test "a function call round trip with Gemini 3 thought signatures relays unchanged", %{
    token: token,
    model: model
  } do
    tools = [
      %{
        "functionDeclarations" => [
          %{
            "name" => "get_weather",
            "description" => "Weather for a city",
            "parameters" => %{
              "type" => "OBJECT",
              "properties" => %{"city" => %{"type" => "STRING"}},
              "required" => ["city"]
            }
          }
        ]
      }
    ]

    first = prompt("What is the weather in Paris? Use the tool.", %{"tools" => tools})
    conn = post(token, "/v1beta/models/#{model}:generateContent", first, session())
    assert conn.status == 200, conn.resp_body
    [%{"content" => model_turn}] = Jason.decode!(conn.resp_body)["candidates"]
    assert [%{"functionCall" => %{"name" => "get_weather"} = call} | _] = model_turn["parts"]

    # Replayed exactly as received, signature and all, as Gemini CLI does.
    answer = %{
      "role" => "user",
      "parts" => [
        %{
          "functionResponse" =>
            %{"name" => "get_weather", "response" => %{"output" => "18C and sunny"}}
            |> then(&if call["id"], do: Map.put(&1, "id", call["id"]), else: &1)
        }
      ]
    }

    session = session()
    second = Map.update!(first, "contents", &(&1 ++ [model_turn, answer]))
    conn = post(token, "/v1beta/models/#{model}:generateContent", second, session)
    assert conn.status == 200, conn.resp_body
    assert conn.resp_body =~ "18"

    row = settled(session)
    assert row.status == "ok"
  end

  test "countTokens and the model listing", %{token: token, model: model} do
    # countTokens takes `contents` alone; a generationConfig is refused.
    body = Map.take(prompt("hello"), ["contents"])
    conn = post(token, "/v1beta/models/#{model}:countTokens", body, session())
    assert conn.status == 200, conn.resp_body
    assert is_integer(Jason.decode!(conn.resp_body)["totalTokens"])

    conn =
      conn(:get, "/v1beta/models")
      |> put_req_header("x-goog-api-key", token)
      |> Gateway.call([])

    assert conn.status == 200
    assert "models/#{model}" in Enum.map(Jason.decode!(conn.resp_body)["models"], & &1["name"])
  end
end
