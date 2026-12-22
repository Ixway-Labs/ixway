defmodule Ixway.Egress.ToolTranslationTest do
  @moduledoc """
  Tool definitions and `tool_choice`, across every ingress dialect, on the
  translated path (ADR-0112).

  Each dialect spells a function tool differently — Anthropic nests its
  schema under `input_schema`, OpenAI Chat wraps the whole definition in a
  `function` object, Responses lays it flat with `parameters` — and only one
  of the three used to survive `Egress.ReqLLM`. The other two reached the
  model as no tools at all, or as a tool with no arguments: a 200 of prose,
  priced and billed, with the caller's agent loop silently broken. The
  capability gate cannot catch it, because it asks whether the *backend*
  supports tools and the limit was ours.

  These drive `Egress.ReqLLM` directly, so translation happens whatever the
  stub's own dialect says. In production it is the dialect mismatch that
  selects this path — a Codex (`:responses`) backend serving a
  `/v1/chat/completions` body is the shape that reported it.
  """
  use ExUnit.Case, async: true

  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.OpenAIStubProvider

  @model "llama-3.1-8b"

  defp backend(base_url) do
    %Backend{
      id: "stub-openai",
      dialect: :openai_chat,
      base_url: base_url,
      auth: :none,
      models: [@model]
    }
  end

  defp egress_request(base_url, dialect, parsed_body) do
    %Egress.Request{
      method: "POST",
      url: base_url <> "/v1/chat/completions",
      headers: [],
      body: Jason.encode!(parsed_body),
      backend: backend(base_url),
      parsed_body: parsed_body,
      ingress_dialect: dialect,
      target_model: parsed_body["model"],
      stream: false,
      receive_timeout: 15_000
    }
  end

  # What actually went out on the wire, for a body of the given dialect.
  defp upstream(dialect, body) do
    base_url = OpenAIStubProvider.start(notify: self())

    assert {:ok, _conn, %Result{}} =
             Egress.ReqLLM.execute(
               egress_request(base_url, dialect, body),
               Plug.Test.conn(:post, "/v1/chat/completions", "")
             )

    assert_receive {:openai_stub_hit, "happy-json", %{body: raw}}
    Jason.decode!(raw)
  end

  defp watch_tool_definition_losses do
    test_pid = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :egress, :translation_loss],
      fn _event, measurements, metadata, _config ->
        if self() == test_pid and metadata.dropped == :tool_definition do
          send(test_pid, {:tool_definition_loss, ref, measurements.count})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)
    ref
  end

  @schema %{
    "type" => "object",
    "properties" => %{"country" => %{"type" => "string"}},
    "required" => ["country"]
  }

  defp openai_body(overrides) do
    Map.merge(
      %{
        "model" => @model,
        "messages" => [%{"role" => "user", "content" => "What is the capital of France?"}],
        "tools" => [
          %{
            "type" => "function",
            "function" => %{
              "name" => "lookup_capital",
              "description" => "Look up a country capital.",
              "parameters" => @schema
            }
          }
        ]
      },
      overrides
    )
  end

  defp responses_body(overrides) do
    Map.merge(
      %{
        "model" => @model,
        "input" => [
          %{
            "type" => "additional_tools",
            "role" => "developer",
            "tools" => [
              %{
                "type" => "namespace",
                "name" => "functions",
                "tools" => [
                  %{
                    "type" => "function",
                    "name" => "lookup_capital",
                    "description" => "Look up a country capital.",
                    "parameters" => @schema
                  }
                ]
              }
            ]
          },
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "capital of France?"}]
          }
        ]
      },
      overrides
    )
  end

  defp anthropic_body(overrides) do
    Map.merge(
      %{
        "model" => @model,
        "max_tokens" => 128,
        "messages" => [%{"role" => "user", "content" => "capital of France?"}],
        "tools" => [
          %{
            "name" => "lookup_capital",
            "description" => "Look up a country capital.",
            "input_schema" => @schema
          }
        ]
      },
      overrides
    )
  end

  describe "OpenAI Chat Completions ingress" do
    test "a function definition reaches upstream instead of being dropped" do
      # The reported bug: ~400 tokens of tool definitions did not move
      # `prompt_tokens` by one, because they never reached the tokenizer.
      # OpenAI wraps the definition in `function`, so it matched no clause
      # and was counted as a translation loss.
      upstream = upstream(:openai_chat, openai_body(%{}))

      assert [%{"type" => "function", "function" => function}] = upstream["tools"]
      assert function["name"] == "lookup_capital"
      assert function["description"] == "Look up a country capital."
      assert function["parameters"]["properties"]["country"] == %{"type" => "string"}
      assert function["parameters"]["required"] == ["country"]
    end

    test "tool_choice: required reaches upstream" do
      # Under the OpenAI spec a compliant backend cannot answer `required`
      # with prose. Dropping it made ixway that backend.
      upstream = upstream(:openai_chat, openai_body(%{"tool_choice" => "required"}))

      assert upstream["tool_choice"] == "required"
    end

    test "a named tool_choice reaches upstream as that name" do
      choice = %{"type" => "function", "function" => %{"name" => "lookup_capital"}}
      upstream = upstream(:openai_chat, openai_body(%{"tool_choice" => choice}))

      assert %{"type" => "function", "function" => %{"name" => "lookup_capital"}} =
               upstream["tool_choice"]
    end

    test "tool_choice is not invented when the client sent none" do
      refute Map.has_key?(upstream(:openai_chat, openai_body(%{})), "tool_choice")
    end

    test "a non-function tool is a loss rather than a malformed definition" do
      # Hosted tools (`web_search`, `code_interpreter`) have no cross-provider
      # equivalent. Dropping one is honest; forwarding a nameless husk is not.
      upstream = upstream(:openai_chat, openai_body(%{"tools" => [%{"type" => "web_search"}]}))

      refute Map.has_key?(upstream, "tools")
    end
  end

  describe "Responses (Codex) ingress" do
    test "a tool's parameter schema survives" do
      # The name always survived, so the tool looked forwarded. Its schema
      # did not: Responses says `parameters` where Anthropic says
      # `input_schema`, and the fallback was an empty object — a tool the
      # model can see but cannot call with an argument.
      upstream = upstream(:responses, responses_body(%{}))

      assert [%{"function" => function}] = upstream["tools"]
      assert function["name"] == "lookup_capital"
      assert function["parameters"]["properties"]["country"] == %{"type" => "string"}
      assert function["parameters"]["required"] == ["country"]
    end

    test "tool_choice: required reaches upstream" do
      upstream = upstream(:responses, responses_body(%{"tool_choice" => "required"}))

      assert upstream["tool_choice"] == "required"
    end

    test "hosted web search is counted as a loss and custom tools still translate" do
      losses = watch_tool_definition_losses()

      body =
        responses_body(%{
          "tools" => [
            %{"type" => "web_search_preview", "search_context_size" => "low"},
            %{"type" => "custom", "name" => "format_answer", "format" => %{"type" => "text"}}
          ],
          "tool_choice" => %{"type" => "web_search_preview"}
        })

      upstream = upstream(:responses, body)

      assert Enum.map(upstream["tools"], & &1["function"]["name"]) == [
               "lookup_capital",
               "format_answer"
             ]

      refute Map.has_key?(upstream, "tool_choice")
      assert_received {:tool_definition_loss, ^losses, 1}
      refute_received {:tool_definition_loss, ^losses, _}
    end
  end

  describe "Anthropic ingress" do
    test "a hosted web search and its named choice are dropped with a tool definition loss" do
      losses = watch_tool_definition_losses()
      body = anthropic_body(%{"tool_choice" => %{"type" => "tool", "name" => "web_search"}})
      search = %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 5}
      upstream = upstream(:anthropic, Map.update!(body, "tools", &[search | &1]))

      assert [%{"type" => "function", "function" => function}] = upstream["tools"]
      assert function["name"] == "lookup_capital"
      assert function["parameters"] == @schema
      refute Map.has_key?(upstream, "tool_choice")

      assert_received {:tool_definition_loss, ^losses, 1}
      refute_received {:tool_definition_loss, ^losses, _}
    end

    test "provider-defined tools each produce a loss and leave no tool to require" do
      losses = watch_tool_definition_losses()

      tools = [
        %{"type" => "web_fetch_20250910", "name" => "web_fetch"},
        %{"type" => "code_execution_20250825", "name" => "code_execution"},
        %{"type" => "bash_20250124", "name" => "bash"},
        %{"type" => "text_editor_20250728", "name" => "str_replace_based_edit_tool"},
        %{
          "type" => "computer_20250124",
          "name" => "computer",
          "display_width_px" => 1024,
          "display_height_px" => 768
        }
      ]

      body = anthropic_body(%{"tools" => tools, "tool_choice" => %{"type" => "any"}})
      upstream = upstream(:anthropic, body)

      refute Map.has_key?(upstream, "tools")
      refute Map.has_key?(upstream, "tool_choice")
      for _ <- tools, do: assert_received({:tool_definition_loss, ^losses, 1})
      refute_received {:tool_definition_loss, ^losses, _}
    end

    test "tool_choice: any reaches upstream as the OpenAI spelling" do
      upstream = upstream(:anthropic, anthropic_body(%{"tool_choice" => %{"type" => "any"}}))

      assert upstream["tool_choice"] == "required"
    end

    test "a named tool_choice reaches upstream as that name" do
      choice = %{"type" => "tool", "name" => "lookup_capital"}
      upstream = upstream(:anthropic, anthropic_body(%{"tool_choice" => choice}))

      assert %{"type" => "function", "function" => %{"name" => "lookup_capital"}} =
               upstream["tool_choice"]
    end
  end
end
