defmodule Ixway.Providers.CloudflareWorkersAITest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Backend
  alias Ixway.Providers.CloudflareWorkersAI, as: Provider

  @account "0123456789abcdef0123456789abcdef"
  @base "https://api.cloudflare.com/client/v4/accounts/#{@account}/ai"
  @model "@cf/openai/gpt-oss-20b"

  test "registered chat adapter keeps the account endpoint and full model identity" do
    assert {:ok, Provider} = ReqLLM.provider(:cloudflare_workers_ai)
    assert {:ok, @base <> "/v1"} = Provider.endpoint(@account)
    assert {:error, _} = Provider.endpoint("../another-account")

    for dialect <- [:openai_chat, nil], suffix <- ["", "/", "/v1", "/v1/"] do
      backend = backend(dialect, @base <> suffix)
      assert backend.base_url == if(dialect, do: @base, else: @base <> "/v1")
      assert backend.provider == :cloudflare_workers_ai
      assert Backend.resolve_auth(backend) == {:headers, [{"authorization", "Bearer test-token"}]}
    end

    assert_raise ArgumentError, ~r/account-scoped endpoint/, fn -> backend(nil, nil) end
    assert_raise ArgumentError, ~r/OpenAI Chat/, fn -> backend(:responses, @base) end

    assert @model in Backend.provider_catalogue(%{provider: :cloudflare_workers_ai})
    refute "typesafe/jev" in Backend.provider_catalogue(%{provider: :cloudflare_workers_ai})
  end

  test "buffered and streaming builds retain tools and account URL" do
    model =
      ReqLLM.model!(%{provider: :cloudflare_workers_ai, model: @model, base_url: @base <> "/v1"})

    tool =
      ReqLLM.Tool.new!(
        name: "lookup",
        description: "Look up a place",
        parameter_schema: [place: [type: :string]],
        callback: fn args -> {:ok, args} end
      )

    opts = [api_key: "test-token", tools: [tool], tool_choice: %{type: "tool", name: "lookup"}]

    assert {:ok, request} = Provider.prepare_request(:chat, model, "Hello", opts)
    [encode] = for {:llm_encode_body, fun} <- request.request_steps, do: fun
    request = request |> encode.() |> Req.Steps.encode_body()
    assert request.url.path == "/chat/completions"
    assert request.options[:base_url] == @base <> "/v1"
    assert Req.Request.get_header(request, "authorization") == ["Bearer test-token"]

    assert %{
             "model" => @model,
             "tool_choice" => %{"type" => "function", "function" => %{"name" => "lookup"}}
           } = Jason.decode!(request.body)

    context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])
    assert {:ok, streamed} = Provider.attach_stream(model, context, opts, ReqLLM.Finch)
    assert streamed.path == "/client/v4/accounts/#{@account}/ai/v1/chat/completions"
    assert Jason.decode!(IO.iodata_to_binary(streamed.body))["model"] == @model
    assert {:error, %ArgumentError{}} = Provider.prepare_request(:embedding, model, "Hello", [])
  end

  test "buffered errors preserve retry-after" do
    for status <- [401, 403, 429, 503] do
      response = %Req.Response{
        status: status,
        headers: %{"retry-after" => ["7"]},
        body: %{"success" => false}
      }

      assert {_, %ReqLLM.Error.API.Request{} = error} =
               Provider.decode_response({Req.new(), response})

      assert error.status == status
      assert error.headers == %{"retry-after" => ["7"]}
    end
  end

  defp backend(dialect, url) do
    Backend.from_config!(%{
      id: "workers-ai",
      provider: :cloudflare_workers_ai,
      dialect: dialect,
      base_url: url,
      models: [@model],
      auth: {:bearer, "test-token"}
    })
  end
end
