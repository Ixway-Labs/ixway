defmodule Ixway.Observe.PromptThread do
  @moduledoc """
  A `/v1/completions` prompt, read back into the conversation it was rendered
  from (ADR-0036).

  The legacy completions endpoint carries `prompt`, a string, and no
  `messages` — so every reader that walks a thread sees nothing and the
  request's spend cannot be placed. On an early deployment that was 805
  requests. But the bodies are not thread-less: **800 of the 805 contain
  `<|im_start|>`**, and every one of those carries `system`, `user`, *and*
  `assistant` blocks. They are chat conversations rendered to a string by the
  client and posted to the older endpoint. The structure is not absent, it is
  encoded.

  ## Recognise, do not guess

  Detection is on explicit template markers, and ChatML is the only family
  implemented because it is the only one real traffic has shown. Chat
  templates are model-specific and any parser is incomplete; the job here is
  to be honest about which case we are in, not to be clever. A prompt with no
  recognised markers is never split speculatively — a *mis*-parsed thread is
  worse than one message, so anything that does not parse cleanly and
  completely is treated as unrecognised:

    * text outside a block that is not whitespace,
    * a role line that is not a bare identifier — which is what catches an
      `<|im_start|>` that appears inside content rather than delimiting it,
    * a stray `<|im_end|>` with no block open.

  The one deliberate looseness is the **trailing open block**: a rendered
  prompt ends `<|im_start|>assistant\\n` with no terminator, because that is
  the cue asking the model to speak. Every prompt in the corpus ends that
  way. An open final block with no content is that cue and is dropped; one
  *with* content is a prefill the model continues, and is kept.

  ## The fallback is one message, never zero

  An unrecognised prompt accretes as a single message carrying the whole
  string. This is the load-bearing half: a one-message thread places the
  spend and names the work, where zero messages loses both. It is also the
  honest shape for a prompt that genuinely is one-shot — the 5 non-ChatML
  rows in the corpus are a synthetic load prompt repeated to 5,808
  characters, which is exactly that.

  The fallback message deliberately carries **no `role` key**, so its block
  hashes `(:messages, nil, …)` — byte-identical to the single text block
  ADR-0029's completions walk already produced. Reconstruction refines that
  decision for prompts it can read and leaves it untouched for prompts it
  cannot.

  ## One reconstruction, two callers

  `Ixway.Observe.Blocks.walk/1` and `Ixway.Observe.Accretion` both go through
  this module, and that is not tidiness — it is a foreign key.
  `message_blocks.block_hash` references `content_blocks(hash)`, and the only
  reason accretion may insert a message's block hashes is that settlement's
  walk already wrote those exact rows from the same body. Reconstructing a
  thread in one walker and not the other inserts message blocks for content
  no block row describes, and the insert fails. The two "independent" repairs
  ADR-0036 names are independent in what they fix and coupled in this.
  """

  @start "<|im_start|>"
  @stop "<|im_end|>"

  # A role is a bare identifier. Anything else means the marker we split on
  # was content rather than a delimiter, and the prompt is unrecognised.
  @role ~r/^[A-Za-z0-9_.\-]+$/

  @typedoc """
  How a thread came to be. `:client` is a thread the client sent as
  `messages` and is never produced here; `:template` was parsed from a
  recognised chat template; `:prompt` is the whole prompt as one message.
  """
  @type provenance :: :client | :template | :prompt

  @doc """
  Reconstructs a completions `prompt` into wire-shaped messages.

  Returns `{provenance, messages}`, where each message is the ordinary
  `%{"role" => …, "content" => …}` map the rest of the observation plane
  already walks. Never returns an empty list for a prompt that has any
  content at all.
  """
  @spec reconstruct(prompt :: binary() | [term()]) :: {provenance(), [map()]}
  def reconstruct(prompt) when is_binary(prompt) do
    case chatml(prompt) do
      {:ok, messages} -> {:template, messages}
      :error -> {:prompt, [%{"content" => prompt}]}
    end
  end

  # A list prompt is a *batch* of independent completions, not a thread, and
  # ADR-0029 already walks it as one block per entry. One message per entry
  # keeps those blocks identical and keeps every entry's spend placeable.
  #
  # The entry is wrapped in a list rather than handed over bare: `content` is
  # lifted, so a bare token-id array like `[1, 2, 3]` would lift to three
  # blocks where ADR-0029 walked it to one `unknown`. Wrapping pins one entry
  # to one block whatever the entry turns out to be.
  def reconstruct(prompt) when is_list(prompt) do
    {:prompt, Enum.map(prompt, &%{"content" => [&1]})}
  end

  defp chatml(prompt) do
    case String.split(prompt, @start, parts: 2) do
      [_no_marker] -> :error
      [lead, rest] -> if blank?(lead), do: blocks(rest, []), else: :error
    end
  end

  # Every block closes, except the last, which may be the open generation cue.
  defp blocks(rest, acc) do
    case String.split(rest, @stop, parts: 2) do
      [open] -> close(open, acc)
      [body, tail] -> continue(body, tail, acc)
    end
  end

  defp continue(body, tail, acc) do
    with {:ok, message} <- block(body),
         {:ok, next} <- after_block(tail) do
      case next do
        :done -> done([message | acc])
        {:more, rest} -> blocks(rest, [message | acc])
      end
    end
  end

  # The trailing open block. Empty content is the cue asking the model to
  # speak and is not a message; content is a prefill and is.
  defp close(open, acc) do
    case block(open) do
      {:ok, %{"content" => content} = message} ->
        if blank?(content), do: done(acc), else: done([message | acc])

      :error ->
        :error
    end
  end

  defp after_block(tail) do
    case String.split(tail, @start, parts: 2) do
      [trailing] -> if blank?(trailing), do: {:ok, :done}, else: :error
      [between, rest] -> if blank?(between), do: {:ok, {:more, rest}}, else: :error
    end
  end

  # A prompt whose only block was the empty generation cue reconstructs to
  # nothing, and nothing is the one answer this module may not give.
  defp done([]), do: :error
  defp done(acc), do: {:ok, Enum.reverse(acc)}

  # `<|im_start|>role\\ncontent`. Content is taken verbatim — it is identity,
  # and trimming it would invent a body the client did not send.
  defp block(chunk) do
    {role, content} =
      case String.split(chunk, "\n", parts: 2) do
        [role_line, content] -> {role_line, content}
        [role_line] -> {role_line, ""}
      end

    role = String.trim(role)

    if Regex.match?(@role, role) and not String.contains?(content, @start) do
      {:ok, %{"role" => role, "content" => content}}
    else
      :error
    end
  end

  defp blank?(text), do: String.trim(text) == ""
end
