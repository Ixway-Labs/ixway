defmodule Ixway.Egress.ErrorMapTest do
  # Pure functions over plain data — safe async.
  use ExUnit.Case, async: true

  alias Ixway.Egress.ErrorMap

  defp openai_error(message, extra \\ %{}) do
    %{"error" => Map.merge(%{"message" => message, "type" => "some_error"}, extra)}
  end

  describe "status mapping table" do
    test "maps each OpenAI status onto the Anthropic envelope member and status" do
      table = [
        {400, 400, "invalid_request_error"},
        {401, 401, "authentication_error"},
        {402, 402, "billing_error"},
        {403, 403, "permission_error"},
        {404, 404, "not_found_error"},
        {429, 429, "rate_limit_error"},
        {500, 500, "api_error"},
        {502, 500, "api_error"},
        {504, 504, "timeout_error"}
      ]

      for {upstream_status, expected_status, expected_type} <- table do
        assert {^expected_status,
                %{"type" => "error", "error" => %{"type" => ^expected_type, "message" => "boom"}}} =
                 ErrorMap.map_openai_error(upstream_status, openai_error("boom"))
      end
    end

    test "503 becomes overloaded_error re-statused to Anthropic's 529" do
      assert {529, %{"type" => "error", "error" => error}} =
               ErrorMap.map_openai_error(503, openai_error("server overloaded"))

      assert error["type"] == "overloaded_error"
      assert error["message"] == "server overloaded"
    end

    test "402 is preserved as billing_error, not remapped into the 4xx catch-all" do
      assert {402, %{"type" => "error", "error" => error}} =
               ErrorMap.map_openai_error(402, openai_error("payment required"))

      assert error["type"] == "billing_error"
      assert error["message"] == "payment required"
    end

    test "504 is preserved as timeout_error, not degraded to api_error/500" do
      assert {504, %{"type" => "error", "error" => error}} =
               ErrorMap.map_openai_error(504, openai_error("upstream timed out"))

      assert error["type"] == "timeout_error"
      assert error["message"] == "upstream timed out"
    end

    test "unmapped 4xx degrades to invalid_request_error at 400" do
      assert {400, %{"error" => %{"type" => "invalid_request_error", "message" => "too big"}}} =
               ErrorMap.map_openai_error(413, openai_error("too big"))
    end
  end

  describe "context-overflow synthesis" do
    test "OpenAI's 'maximum context length' phrasing synthesizes 'prompt is too long'" do
      message =
        "This model's maximum context length is 8192 tokens. " <>
          "However, your messages resulted in 10000 tokens."

      assert {400, %{"error" => error}} = ErrorMap.map_openai_error(400, openai_error(message))
      assert error["type"] == "invalid_request_error"
      assert String.contains?(error["message"], "prompt is too long")
      # The original wording rides behind the synthesized literal, for humans.
      assert String.contains?(error["message"], message)
    end

    test "the context_length_exceeded code phrasing synthesizes 'prompt is too long'" do
      message = "Request rejected: context_length_exceeded"

      assert {400, %{"error" => error}} = ErrorMap.map_openai_error(400, openai_error(message))
      assert error["type"] == "invalid_request_error"
      assert String.contains?(error["message"], "prompt is too long")
    end

    test "the 'reduce the length' phrasing synthesizes 'prompt is too long'" do
      message = "Please reduce the length of the messages or completion."

      assert {400, %{"error" => error}} = ErrorMap.map_openai_error(400, openai_error(message))
      assert error["type"] == "invalid_request_error"
      assert String.contains?(error["message"], "prompt is too long")
    end

    test "a context overflow reported under a non-400 status still maps to invalid_request_error" do
      message = "This model's maximum context length is 8192 tokens."

      assert {400, %{"error" => %{"type" => "invalid_request_error"}}} =
               ErrorMap.map_openai_error(500, openai_error(message))
    end
  end

  describe "message preservation" do
    test "a non-overflow upstream message passes through byte-identical" do
      message = "Invalid value for 'temperature': must be between 0 and 2."

      assert {400, %{"error" => %{"message" => ^message}}} =
               ErrorMap.map_openai_error(400, openai_error(message))
    end

    test "accepts the bare inner error object (ReqLLM streaming failure shape)" do
      assert {401, %{"error" => %{"type" => "authentication_error", "message" => "bad key"}}} =
               ErrorMap.map_openai_error(401, %{
                 "message" => "bad key",
                 "code" => "invalid_api_key"
               })
    end

    test "accepts Ollama's string-valued error field" do
      assert {404, %{"error" => %{"type" => "not_found_error", "message" => "model not found"}}} =
               ErrorMap.map_openai_error(404, %{"error" => "model not found"})
    end

    test "accepts a JSON binary body" do
      body = ~s({"error":{"message":"quota exceeded","type":"insufficient_quota"}})

      assert {429, %{"error" => %{"type" => "rate_limit_error", "message" => "quota exceeded"}}} =
               ErrorMap.map_openai_error(429, body)
    end
  end

  describe "malformed upstream bodies" do
    test "non-JSON text keeps the raw text as the message in a generic api_error envelope" do
      raw = "<html><body>Bad Gateway</body></html>"

      assert {500, %{"type" => "error", "error" => error}} =
               ErrorMap.map_openai_error(502, raw)

      assert error["type"] == "api_error"
      assert error["message"] == raw
    end

    test "a nil body falls back to a status-bearing message" do
      assert {500, %{"error" => %{"type" => "api_error", "message" => message}}} =
               ErrorMap.map_openai_error(500, nil)

      assert String.contains?(message, "500")
    end

    test "an empty JSON object falls back to a status-bearing message" do
      assert {401, %{"error" => %{"type" => "authentication_error", "message" => message}}} =
               ErrorMap.map_openai_error(401, %{})

      assert String.contains?(message, "401")
    end
  end
end
