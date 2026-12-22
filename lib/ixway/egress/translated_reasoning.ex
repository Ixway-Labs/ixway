defmodule Ixway.Egress.TranslatedReasoning do
  @moduledoc """
  Reasoning the translated path relays, and the marker that keeps it from
  reaching a provider that would refuse it (ADR-0197).

  A translated upstream's reasoning arrives as ReqLLM `:reasoning_delta`
  events, and each client dialect has its own container for it: OpenAI
  Chat's `reasoning_content` delta, an Anthropic `thinking` block, a Responses
  `reasoning` item. Two of those containers carry a provider credential
  beside the text — Anthropic's `signature`, the Responses
  `encrypted_content` — that the provider verifies when the client sends the
  block back in a later turn, and ixway cannot mint either. So a translated
  block carries `marker/0` in that field instead.

  The client keeps the block in its history and replays it. If a later turn
  of the same session is relayed byte-for-byte to the real provider —
  failover, a routing change, an intent whose next turn ranks a native
  backend first — the provider would refuse the turn over a signature it did
  not issue. `scrub/3` runs before every relay and removes exactly the blocks
  that carry the marker. Codex re-serializes a reasoning item without its
  `id`, which is why the marker sits in `encrypted_content` and not in the
  id.

  ## Who sees it

  `visible?/2` answers per request, from the client's own body:

  - **OpenAI Chat** always: `reasoning_content` is the field LiteLLM, vLLM
    and DeepSeek all emit, and a client that does not know it ignores it.
  - **Anthropic** when the client turned thinking on (`enabled` or
    `adaptive`) and did not ask for it `omitted`. The real API returns
    thinking only then, and a client that never asked has no reason to expect
    a block it then has to replay.
  - **Responses** when the client asked for a reasoning `summary` (Codex
    does by default). The text goes in the summary part because that is the
    only reasoning a Responses client renders unprompted; it is the
    upstream's reasoning as it streamed, which from an open-weight model is
    the raw chain of thought, not a summary of it.

  Reasoning a client does not see is a `:reasoning` translation loss, as all
  of it was before.
  """

  # Never a valid signature or ciphertext, so a provider that did see it would
  # refuse it rather than misread it — the scrub is what makes that moot.
  @marker "ixway-translated-reasoning"

  @doc "The value a translated block carries where a provider credential would be."
  @spec marker() :: String.t()
  def marker, do: @marker

  @doc "Whether a client speaking `dialect` that sent `body` is shown translated reasoning."
  @spec visible?(dialect :: atom(), body :: map() | nil) :: boolean()
  def visible?(:openai_chat, _body), do: true

  def visible?(:anthropic, %{"thinking" => %{"type" => type} = thinking})
      when type in ["enabled", "adaptive"],
      do: thinking["display"] != "omitted"

  def visible?(:responses, %{"reasoning" => %{"summary" => summary}})
      when is_binary(summary),
      do: summary != "none"

  # Gemini shows thoughts only when `thinkingConfig.includeThoughts` asked
  # for them; the projection carries that as `include_thoughts` (ADR-0294).
  def visible?(:gemini, %{"include_thoughts" => true}), do: true

  def visible?(_dialect, _body), do: false

  @doc """
  The body to relay to a provider: `raw_body` itself unless it carries a
  translated block, and then `parsed` without those blocks, re-encoded.

  Only Anthropic and Responses bodies can carry one. An assistant message the
  removal empties is dropped too, since Anthropic refuses an empty one and
  merges the consecutive user turns that leaves. The common case — no marker
  anywhere — costs one `:binary.match/2` over the body.
  """
  @spec scrub(raw_body :: binary(), parsed :: map(), dialect :: atom()) :: binary()
  def scrub(raw_body, parsed, dialect)
      when dialect in [:anthropic, :responses] and is_binary(raw_body) and is_map(parsed) do
    case :binary.match(raw_body, @marker) do
      :nomatch -> raw_body
      _found -> rewrite(raw_body, parsed, dialect)
    end
  end

  def scrub(raw_body, _parsed, _dialect), do: raw_body

  defp rewrite(raw_body, %{"messages" => messages} = parsed, :anthropic)
       when is_list(messages) do
    {kept, removed} = Enum.flat_map_reduce(messages, 0, &scrub_message/2)
    encode_if_removed(raw_body, parsed, "messages", kept, removed, :anthropic)
  end

  defp rewrite(raw_body, %{"input" => input} = parsed, :responses) when is_list(input) do
    kept = Enum.reject(input, &translated_item?/1)
    removed = length(input) - length(kept)
    encode_if_removed(raw_body, parsed, "input", kept, removed, :responses)
  end

  # The marker appeared somewhere else — in text, say, this module's own
  # source being discussed. Nothing to remove.
  defp rewrite(raw_body, _parsed, _dialect), do: raw_body

  defp scrub_message(%{"role" => "assistant", "content" => blocks} = message, removed)
       when is_list(blocks) do
    case Enum.reject(blocks, &translated_block?/1) do
      ^blocks -> {[message], removed}
      [] -> {[], removed + length(blocks)}
      kept -> {[%{message | "content" => kept}], removed + length(blocks) - length(kept)}
    end
  end

  defp scrub_message(message, removed), do: {[message], removed}

  defp translated_block?(%{"type" => "thinking", "signature" => @marker}), do: true
  defp translated_block?(_block), do: false

  defp translated_item?(%{"type" => "reasoning", "encrypted_content" => @marker}), do: true
  defp translated_item?(_item), do: false

  defp encode_if_removed(raw_body, _parsed, _key, _kept, 0, _dialect), do: raw_body

  defp encode_if_removed(_raw_body, parsed, key, kept, removed, dialect) do
    :telemetry.execute(
      [:ixway, :egress, :translated_reasoning_scrubbed],
      %{count: removed},
      %{dialect: dialect}
    )

    Jason.encode!(Map.put(parsed, key, kept))
  end
end
