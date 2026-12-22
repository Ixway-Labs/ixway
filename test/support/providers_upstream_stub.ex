defmodule IxwayWeb.ProvidersUpstreamStub do
  @moduledoc """
  A loopback provider for the Add-provider wizard's tests: Anthropic's
  model list, OpenAI's, Ollama's and OpenCode Go's. It tells the test process which key
  a model-list read carried.
  """
  use Plug.Router
  plug :match
  plug :dispatch

  # Anthropic's model list, newest first; one older dated snapshot.
  get "/v1/models" do
    key =
      case Plug.Conn.get_req_header(conn, "authorization") do
        ["Bearer " <> bearer] -> [bearer]
        _ -> Plug.Conn.get_req_header(conn, "x-api-key")
      end

    send(conn.private.test_pid, {:models_read, key})

    json(conn, %{
      data: [
        %{id: "claude-opus-5-5"},
        %{id: "claude-sonnet-5-5"},
        %{id: "claude-3-7-sonnet-20250219"}
      ],
      has_more: false
    })
  end

  # OpenAI's model list, under a prefix of its own: a flat-priced model, a
  # length-banded one, a long fine-tune ID the catalogue does not list and an
  # older dated snapshot.
  get "/openai/v1/models" do
    json(conn, %{
      object: "list",
      data: [
        %{id: "gpt-6.2-astra", object: "model"},
        %{id: "gpt-4.1", object: "model"},
        %{
          id: "ft:gpt-4.1:acme-research-laboratory:customer-support-triage-v3:AbCdEf12",
          object: "model"
        },
        %{id: "gpt-4.1-20250414", object: "model"}
      ]
    })
  end

  get "/inference/go/openai/v1/models" do
    json(conn, %{
      data: [
        %{id: "glm-5.3", type: "chat"},
        %{id: "second-chat", type: "chat"},
        %{id: "embedding", type: "embedding"},
        %{id: "decision", type: "decision"}
      ]
    })
  end

  # Ollama's own model list and per-model capabilities.
  get "/api/tags" do
    json(conn, %{models: [%{name: "qwen3-coder:30b"}, %{name: "gpt-oss:120b"}]})
  end

  post "/api/show" do
    json(conn, %{capabilities: ["completion", "tools"]})
  end

  match _ do
    send_resp(conn, 404, "no such path")
  end

  defp json(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
end
