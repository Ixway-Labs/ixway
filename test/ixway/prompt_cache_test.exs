defmodule Ixway.PromptCacheTest do
  use ExUnit.Case, async: false

  alias Ixway.PromptCache

  setup do
    previous = Application.get_env(:ixway, PromptCache)

    Application.put_env(:ixway, PromptCache,
      enabled: true,
      evidence_override: true,
      provider_limit: 4
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, PromptCache, previous),
        else: Application.delete_env(:ixway, PromptCache)
    end)

    :ok
  end

  test "adds one ephemeral marker to the last tool and preserves every other byte" do
    body =
      ~s({ "model":"claude", "tools" : [ {"name":"first"}, { "name" : "last" } ], "messages": [] })

    result = PromptCache.apply(body, :messages, :anthropic, session("add"), nil)

    assert result.outcome == :marked

    assert result.body ==
             ~s({ "model":"claude", "tools" : [ {"name":"first"}, { "name" : "last" ,"cache_control":{"type":"ephemeral"}} ], "messages": [] })
  end

  test "does not add a tool marker when the client supplied one" do
    body =
      ~s({"tools":[{"name":"one","cache_control":{"type":"ephemeral"}},{"name":"two"}],"messages":[]})

    result = PromptCache.apply(body, :messages, :anthropic, session("preserve"), nil)

    assert result.outcome == :preserved
    assert result.body == body
  end

  test "removes only the oldest accumulated per-turn marker beyond the provider limit" do
    marked =
      for index <- 0..4 do
        ~s({"role":"user","content":[{"type":"text","text":"#{index}","cache_control":{"type":"ephemeral"}}]})
      end

    body = ~s({"tools":[{"name":"one"}],"messages":[#{Enum.join(marked, ",")}]})
    result = PromptCache.apply(body, :messages, :anthropic, session("trim"), nil)

    assert result.outcome == :trimmed
    assert result.removed == 1
    refute result.body =~ ~s("text":"0","cache_control")
    assert result.body =~ ~s("text":"0")
    assert length(Regex.scan(~r/"cache_control"/, result.body)) == 4
  end

  test "fails open when protected markers alone exceed the provider limit" do
    body =
      ~s({"cache_control":{},"tools":[{"name":"one","cache_control":{}},{"name":"two","cache_control":{}},{"name":"three","cache_control":{}},{"name":"four","cache_control":{}}],"messages":[]})

    result = PromptCache.apply(body, :messages, :anthropic, session("protected"), nil)

    assert result.outcome == :limit_unresolved
    assert result.body == body
  end

  test "fails open on malformed bytes and skips translated or unsupported dialects" do
    malformed = PromptCache.apply(~s({"tools":[), :messages, :anthropic, session("bad"), nil)
    assert malformed.outcome == :scan_error
    assert malformed.body == ~s({"tools":[)

    responses = PromptCache.apply("{}", :responses, :responses, session("responses"), nil)
    assert responses.outcome == :passthrough
  end

  test "translation loss is explicit in the envelope" do
    body = ~s({"tools":[{"name":"one"}],"messages":[]})
    result = PromptCache.apply(body, :messages, :anthropic, session("translation"), nil)

    assert PromptCache.to_envelope(result, :req_llm).outcome == :translation_unapplied
  end

  test "session assignment is sticky and kill switch applies immediately" do
    body = ~s({"tools":[{"name":"one"}],"messages":[]})
    session = session("sticky")
    assert PromptCache.apply(body, :messages, :anthropic, session, nil).arm == :discipline

    Application.put_env(:ixway, PromptCache, enabled: false, evidence_override: true)
    assert PromptCache.apply(body, :messages, :anthropic, session, nil).arm == :passthrough

    Application.put_env(:ixway, PromptCache, enabled: true, evidence_override: true)
    assert PromptCache.apply(body, :messages, :anthropic, session, nil).arm == :discipline
  end

  test "automatic Anthropic placement can use the one-hour tier without tools" do
    with_env("IXWAY_PROMPT_CACHE_ANTHROPIC_MODE", "automatic", fn ->
      with_env("IXWAY_PROMPT_CACHE_ANTHROPIC_TTL", "1h", fn ->
        body = ~s({"model":"claude","messages":[]})
        result = PromptCache.apply(body, :messages, :anthropic, session("automatic"), nil)

        assert result.outcome == :marked

        assert Jason.decode!(result.body)["cache_control"] == %{
                 "type" => "ephemeral",
                 "ttl" => "1h"
               }
      end)
    end)
  end

  test "OpenAI key is tenant and session scoped, preserves client key, and excludes managed Codex" do
    with_env("IXWAY_PROMPT_CACHE_OPENAI_KEY_ENABLED", "true", fn ->
      opts = [native_openai: true, virtual_key_id: "key-a", model: "gpt-5.5"]
      session = session("openai")
      body = ~s({"model":"gpt-5.5","input":"hello"})

      result = PromptCache.apply(body, :responses, :responses, session, nil, opts)
      assert result.outcome == :keyed
      assert String.starts_with?(Jason.decode!(result.body)["prompt_cache_key"], "ixway-")

      assert PromptCache.apply(result.body, :responses, :responses, session, nil, opts).outcome ==
               :preserved

      other = PromptCache.apply(body, :responses, :responses, session("other"), nil, opts)

      refute Jason.decode!(other.body)["prompt_cache_key"] ==
               Jason.decode!(result.body)["prompt_cache_key"]

      codex =
        PromptCache.apply(body, :responses, :responses, session("codex"), nil,
          native_openai: false,
          virtual_key_id: "key-a",
          model: "gpt-5.5"
        )

      assert codex.outcome == :passthrough
      assert codex.body == body

      assert PromptCache.apply(body, :responses, :responses, session("newer"), nil,
               native_openai: true,
               virtual_key_id: "key-a",
               model: "gpt-5.6"
             ).outcome == :passthrough
    end)
  end

  test "newer native OpenAI Responses places a write only after a long developer prefix" do
    with_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED", "true", fn ->
      stable = String.duplicate("stable instructions and examples ", 150)

      body =
        ~s({"model":"gpt-6","reasoning":{"effort":"low"},"input":[{"role":"developer","content":[{"type":"input_text","text":"#{stable}"}]},{"role":"user","content":"variable task"},{"type":"configuration_update","reasoning":{"effort":"high"}}]})

      opts = [native_openai: true, virtual_key_id: "key-a", model: "gpt-6"]
      result = PromptCache.apply(body, :responses, :responses, session("explicit"), nil, opts)
      decoded = Jason.decode!(result.body)

      assert result.outcome == :explicit_marked
      assert result.markers_after == 1
      assert result.reason == :long_developer_prefix
      assert result.classifier_revision == "stable-developer-prefix@1"
      assert decoded["prompt_cache_options"] == %{"mode" => "explicit"}

      assert get_in(decoded, [
               "input",
               Access.at(0),
               "content",
               Access.at(0),
               "prompt_cache_breakpoint"
             ]) ==
               %{"mode" => "explicit"}

      assert Enum.at(decoded["input"], 2) == %{
               "type" => "configuration_update",
               "reasoning" => %{"effort" => "high"}
             }

      assert result.body =~ ~s("role":"user","content":"variable task")
    end)
  end

  test "explicit mode skips writes without a long stable prefix and preserves client controls" do
    with_env("IXWAY_PROMPT_CACHE_OPENAI_EXPLICIT_ENABLED", "true", fn ->
      opts = [native_openai: true, virtual_key_id: "key-a", model: "gpt-5.6"]
      body = ~s({"model":"gpt-5.6","input":[{"role":"user","content":"one shot"}]})
      result = PromptCache.apply(body, :responses, :responses, session("skip"), nil, opts)

      assert result.outcome == :explicit_skipped
      assert result.reason == :no_supported_prefix
      assert Jason.decode!(result.body)["prompt_cache_options"] == %{"mode" => "explicit"}
      refute result.body =~ "prompt_cache_breakpoint"

      controlled =
        ~s({"model":"gpt-5.6","prompt_cache_options":{"mode":"implicit"},"input":[{"role":"user","content":"hello"}]})

      preserved =
        PromptCache.apply(controlled, :responses, :responses, session("client"), nil, opts)

      assert preserved.outcome == :preserved
      assert preserved.reason == :client_control
      assert preserved.body == controlled

      managed =
        PromptCache.apply(body, :responses, :responses, session("managed"), nil,
          native_openai: false,
          virtual_key_id: "key-a",
          model: "gpt-5.6"
        )

      assert managed.arm == :passthrough
      assert managed.body == body
    end)
  end

  defp with_env(key, value, fun) do
    previous = System.get_env(key)
    System.put_env(key, value)

    try do
      fun.()
    after
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end
  end

  defp session(id), do: %{id: "prompt-cache-#{id}", source: "asserted"}
end
