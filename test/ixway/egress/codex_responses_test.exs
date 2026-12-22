defmodule Ixway.Egress.CodexResponsesTest do
  use ExUnit.Case, async: true

  alias Ixway.CodexStubProvider
  alias Ixway.Egress
  alias Ixway.Gateway.Backend
  alias ReqLLM.Error.API.Request, as: RequestError

  test "native preparation errors carry the unsent connection and never open a socket" do
    url = CodexStubProvider.start(notify: self())
    body = %{"model" => "gpt-5-codex", "input" => "Hello", "stream" => true}

    request = %Egress.Request{
      method: "POST",
      url: url,
      headers: [{"authorization", "Bearer invalid-oauth-without-account-claims"}],
      body: Jason.encode!(body),
      backend: %Backend{id: "codex", provider: :openai_codex, base_url: url, auth: :none},
      parsed_body: body,
      ingress_dialect: :responses,
      target_model: body["model"],
      stream: true
    }

    conn = Plug.Test.conn(:post, "/v1/responses")

    assert {:error, returned, %RequestError{reason: reason}} =
             Egress.ReqLLM.execute(request, conn)

    assert returned == conn
    assert reason =~ "chatgpt_account_id"
    refute_receive {:codex_stub_hit, _, _}
  end
end
