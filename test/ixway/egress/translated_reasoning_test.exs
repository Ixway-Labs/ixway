defmodule Ixway.Egress.TranslatedReasoningTest do
  @moduledoc """
  A reasoning block ixway minted on the translated path must never reach a
  provider that verifies it (ADR-0197). Anthropic refuses a `thinking` block
  whose signature it did not issue, and the Responses API one whose
  `encrypted_content` it cannot decrypt — so a session that wandered from a
  translated backend back to a native one would fail every later turn.
  """
  use ExUnit.Case, async: true

  alias Ixway.Egress.TranslatedReasoning

  @marker TranslatedReasoning.marker()

  defp thinking(text, signature),
    do: %{"type" => "thinking", "thinking" => text, "signature" => signature}

  defp anthropic(messages),
    do: %{"model" => "claude-x", "max_tokens" => 64, "messages" => messages}

  defp scrub(body, dialect) do
    raw = Jason.encode!(body)
    {raw, TranslatedReasoning.scrub(raw, body, dialect)}
  end

  describe "visible?/2" do
    test "OpenAI Chat clients always see it" do
      assert TranslatedReasoning.visible?(:openai_chat, %{})
    end

    test "Anthropic clients see it only when they turned thinking on" do
      assert TranslatedReasoning.visible?(:anthropic, %{
               "thinking" => %{"type" => "enabled", "budget_tokens" => 1024}
             })

      assert TranslatedReasoning.visible?(:anthropic, %{"thinking" => %{"type" => "adaptive"}})
      refute TranslatedReasoning.visible?(:anthropic, %{"thinking" => %{"type" => "disabled"}})
      refute TranslatedReasoning.visible?(:anthropic, %{})

      refute TranslatedReasoning.visible?(:anthropic, %{
               "thinking" => %{"type" => "enabled", "display" => "omitted"}
             })
    end

    test "Responses clients see it only when they asked for a summary" do
      assert TranslatedReasoning.visible?(:responses, %{
               "reasoning" => %{"effort" => "medium", "summary" => "auto"}
             })

      refute TranslatedReasoning.visible?(:responses, %{"reasoning" => %{"effort" => "high"}})
      refute TranslatedReasoning.visible?(:responses, %{"reasoning" => %{"summary" => nil}})
      refute TranslatedReasoning.visible?(:responses, %{"reasoning" => %{"summary" => "none"}})
      refute TranslatedReasoning.visible?(:responses, %{})
    end
  end

  describe "scrub/3 on an Anthropic body" do
    test "removes a translated thinking block and keeps the provider's own" do
      native = thinking("the provider's", "EqQBCgIYAhIM")

      body =
        anthropic([
          %{"role" => "user", "content" => "one"},
          %{
            "role" => "assistant",
            "content" => [thinking("ixway's", @marker), %{"type" => "text", "text" => "a"}]
          },
          %{"role" => "user", "content" => "two"},
          %{"role" => "assistant", "content" => [native, %{"type" => "text", "text" => "b"}]},
          %{"role" => "user", "content" => "three"}
        ])

      {_raw, scrubbed} = scrub(body, :anthropic)
      messages = Jason.decode!(scrubbed)["messages"]

      assert Enum.at(messages, 1)["content"] == [%{"type" => "text", "text" => "a"}]
      assert Enum.at(messages, 3)["content"] == [native, %{"type" => "text", "text" => "b"}]
    end

    test "drops an assistant message the removal empties" do
      body =
        anthropic([
          %{"role" => "user", "content" => "one"},
          %{"role" => "assistant", "content" => [thinking("cut off", @marker)]},
          %{"role" => "user", "content" => "two"}
        ])

      {_raw, scrubbed} = scrub(body, :anthropic)

      assert Enum.map(Jason.decode!(scrubbed)["messages"], & &1["content"]) == ["one", "two"]
    end

    test "returns the client's own bytes when nothing carries the marker" do
      body =
        anthropic([
          # The marker in prose — this module discussed in a coding session —
          # is not a translated block.
          %{"role" => "user", "content" => "what does #{@marker} mean?"},
          %{"role" => "assistant", "content" => [thinking("native", "EqQB")]}
        ])

      {raw, scrubbed} = scrub(body, :anthropic)
      assert scrubbed === raw
    end

    test "reports what it removed" do
      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:ixway, :egress, :translated_reasoning_scrubbed]
        ])

      body =
        anthropic([
          %{"role" => "assistant", "content" => [thinking("x", @marker), thinking("y", @marker)]}
        ])

      scrub(body, :anthropic)

      assert_received {[:ixway, :egress, :translated_reasoning_scrubbed], ^ref, %{count: 2},
                       %{dialect: :anthropic}}
    end
  end

  describe "scrub/3 on a Responses body" do
    test "removes a translated reasoning item, which Codex replays without its id" do
      translated = %{
        "type" => "reasoning",
        "summary" => [%{"type" => "summary_text", "text" => "ixway's"}],
        "encrypted_content" => @marker
      }

      native = %{"type" => "reasoning", "summary" => [], "encrypted_content" => "gAAAAB"}
      message = %{"type" => "message", "role" => "assistant", "content" => []}

      body = %{"model" => "gpt-5", "input" => [translated, message, native]}

      {_raw, scrubbed} = scrub(body, :responses)
      assert Jason.decode!(scrubbed)["input"] == [message, native]
    end

    test "leaves a body without one alone" do
      body = %{"model" => "gpt-5", "input" => "hello"}
      {raw, scrubbed} = scrub(body, :responses)
      assert scrubbed === raw
    end
  end

  test "the published streaming contract names the marker the code sends" do
    assert Ixway.ClientContract.streaming()["translated_reasoning"]["marker"] == @marker
  end

  test "an OpenAI Chat body is never rewritten" do
    body = %{
      "model" => "gpt-x",
      "messages" => [%{"role" => "assistant", "content" => @marker}]
    }

    {raw, scrubbed} = scrub(body, :openai_chat)
    assert scrubbed === raw
  end
end
