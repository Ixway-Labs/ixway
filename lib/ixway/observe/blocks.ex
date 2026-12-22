defmodule Ixway.Observe.Blocks do
  @moduledoc """
  Content-addressed block walking — the mechanism the whole observation plane
  is built on.

  Every block in a request is hashed in render order **tools → system →
  messages**, and the resulting hash does four jobs at once: prefix-chain
  index, cache-prefix identity, token-measurement memo key, and storage dedup
  key. On the reference corpus that is 1,041 positions over 150 unique blocks —
  a 6.9× dedup, which is the conversation-replay cost of an agent harness made
  visible.

  ## Canonicalization is what makes the hash mean anything

  The wire is not a stable serialization of its own content. Two things in the
  reference corpus prove it, and both were found by measurement rather than by
  reading the vendor's documentation:

  **`cache_control` moves.** Breakpoints migrate between requests over
  byte-identical content — 11 of 150 blocks carry two or three different values.
  Hashing it loses **every** prefix edge in the corpus. It is recorded per
  position, never in the hash.

  **Content representation drifts.** The same logical message is sent as
  `content: [{"type":"text",…}]` in one request and replayed as a bare
  `content: "…"` string in the next. Hashing the wire form reads that cosmetic
  re-serialization as a new block, and the prefix chain breaks on the first
  turn of every session. Bare strings are lifted to their block form before
  hashing.

  `caller` is also dropped: streamed `tool_use` blocks carry
  `caller: {"type": "direct"}` which the client strips when replaying history.
  It appears 5× in corpus responses and 0× in its requests, so unlike a reference
  implementation — which kept a second `replay_hash` for this — one hash
  suffices here.

  ## One vocabulary, before any of this runs

  Every body reaches the hash through `Ixway.Chat.Canonical.body/1`, so a
  tool call is a `tool_use` block and its answer a `tool_result` block
  whichever dialect carried them (ADR-0113). Before that, a Chat Completions
  assistant turn hashed as `{"text":"","type":"text"}` — one 27-character
  block shared by every tool-calling turn in the database, with the whole
  `tool_calls` array dropped — and its result hashed as opaque text whose
  `tool_call_id` no reader could reach.

  ## Open list, always

  Unknown block types persist as their wire `type` and unknown shapes degrade to
  `"unknown"` rather than raising. The format is verified against exactly one
  client build, and an unrecognized block must not take down ingestion for every
  request behind it. The corpus already sends `role: "system"` *inside*
  `messages` — 15 occurrences over 11 requests — which the documented Anthropic
  Messages API does not admit.
  """

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Responses
  alias Ixway.Dialect.Responses.ToolOutcome
  alias Ixway.Observe.{Block, Blocks.Encoder, Invocations, PromptThread, ToolCalls}

  @hash_version 1

  @preimage_prefix "ixway.block.v"

  # Domain-separated from the block hash: the two are taken over overlapping
  # bytes and must never be comparable.
  @call_preimage_prefix "ixway.call.v"

  # Removed at every depth before hashing. `cache_control` is an observation
  # about one send; `caller` is added by the streaming encoder and stripped by
  # the client on replay. Neither is identity.
  @non_identity ~w(cache_control caller)

  @thinking_types ~w(thinking redacted_thinking)

  @doc "The block-hash wire version. Bump only with a new `hash/4` clause."
  @spec hash_version() :: pos_integer()
  def hash_version, do: @hash_version

  @doc """
  Walks a decoded request body into positioned, hashed blocks.

  Render order is `tools → system → messages`, and `position` is a single
  sequence across all three — the prefix comparison is over that sequence, so
  a block moving between sections is a different prefix.
  """
  @spec walk(request_body :: map()) :: [Block.t()]
  def walk(body), do: body |> walk_counted() |> elem(0)

  @doc """
  `walk/1`, with how many messages the walk read.

  A message with no content has no blocks, so its existence is invisible in
  the walk — and accretion, which reads a request's new messages from its
  stored blocks rather than its body (ADR-0146), must know it was there. The
  count comes from the same projection the walk reads, so the two cannot
  disagree. It is nil for a prompt: that thread is reconstructed from a
  rendered template, and accretion reads it from the capture.
  """
  @spec walk_counted(request_body :: map()) :: {[Block.t()], non_neg_integer() | nil}
  def walk_counted(%{"input" => input} = body) when is_list(input) or is_binary(input) do
    # A Responses body (Codex CLI) states none of the three sections at the
    # top level. Projecting it into them — rather than teaching this walker
    # a fourth vocabulary — is what makes a Codex thread hash on the same
    # terms as a Claude Code one, so `mix ixway.reingest` and the flame tree
    # do not need a per-dialect branch downstream.
    body
    |> Responses.block_sections()
    |> walk_counted()
  end

  # A Gemini body (ADR-0294) states its turns under `contents`, as `parts`.
  # Projected onto the same three sections, for the reason the Responses
  # clause above gives; `Ixway.Dialect.Gemini.block_sections/1` is the one
  # projection, shared with classification, accretion and translation.
  def walk_counted(%{"contents" => contents} = body) when is_list(contents) do
    body
    |> Gemini.block_sections()
    |> walk_counted()
  end

  # A legacy `/v1/completions` body: no messages, no sections — the prompt is
  # the content. Walking it keeps these requests eligible for the graph
  # instead of sitting in the audit as undiagnosable roots. A grown prompt
  # hashes as a new block, so multi-turn completions diagnose as roots rather
  # than chain; substring-prefix chaining is a different mechanism and
  # deliberately not smuggled in here.
  #
  # ADR-0036 reads the prompt back into the conversation it was rendered from
  # where it recognises the template. The unrecognised case is unchanged by
  # construction: the fallback message carries no role, so its block hashes
  # `(:messages, nil, …)` exactly as ADR-0029's one-block walk did.
  def walk_counted(%{"prompt" => prompt} = body)
      when (is_binary(prompt) or is_list(prompt)) and not is_map_key(body, "messages") do
    {_provenance, messages} = PromptThread.reconstruct(prompt)

    {body |> Map.delete("prompt") |> Map.put("messages", messages) |> walk(), nil}
  end

  def walk_counted(%{} = body) do
    # Every remaining body is read in the canonical vocabulary (ADR-0113).
    # `Canonical.body/1` is the identity on an Anthropic one — the shapes it
    # rewrites cannot occur there — so this is not a dialect branch and needs
    # no guard to stay in step with `Classify.classify/2` and
    # `Accretion.thread_messages/1`, which is exactly what went wrong when
    # "is this a projection" had three spellings (ADR-0075).
    # Chat tool results are read with their outcome beside them first;
    # `Canonical.body/1` then leaves the already-canonical messages alone.
    body =
      case body do
        %{"messages" => messages} ->
          Map.put(body, "messages", ToolOutcome.chat_messages(messages))

        _absent ->
          body
      end
      |> Canonical.body()

    tools = body |> Map.get("tools") |> List.wrap() |> Enum.with_index()
    system = body |> Map.get("system") |> lift_content() |> Enum.with_index()
    messages = body |> Map.get("messages") |> List.wrap() |> Enum.with_index()

    tool_blocks = for {tool, index} <- tools, do: {:tools, 0, index, nil, tool}
    system_blocks = for {block, index} <- system, do: {:system, 0, index, nil, block}

    message_blocks =
      for {message, message_index} <- messages,
          {block, block_index} <-
            message |> Map.get("content") |> lift_content() |> Enum.with_index() do
        {:messages, message_index, block_index, Map.get(message, "role"), block}
      end

    blocks =
      (tool_blocks ++ system_blocks ++ message_blocks)
      |> Enum.with_index()
      |> Enum.map(fn {{section, message_index, block_index, role, raw}, position} ->
        build(position, section, message_index, block_index, role, raw)
      end)

    {blocks, length(messages)}
  end

  def walk_counted(_body), do: {[], nil}

  @doc """
  Walks an assembled response into blocks.

  Hashed as `(:messages, "assistant", …)` — deliberately **identical** to how
  the same content will hash when the client replays it in the next request's
  history. That is not a shortcut: a response block and its replayed copy are
  the same content, so making them the same row is the truth, and it is what
  lets an output attribution be claimed by the message node the next request
  creates.
  """
  @spec walk_response(blocks :: [map()]) :: [Block.t()]
  def walk_response(blocks) when is_list(blocks) do
    blocks
    |> Enum.with_index()
    |> Enum.map(fn {raw, index} ->
      build(index, :messages, 0, index, "assistant", raw)
    end)
  end

  def walk_response(_blocks), do: []

  @doc """
  Lifts a wire `content` value into a list of blocks.

  This is the drift fix. `content: "hello"` and
  `content: [%{"type" => "text", "text" => "hello"}]` are the same message, and
  the client sends both forms for the same logical content across a single
  conversation.
  """
  @spec lift_content(content :: term()) :: [term()]
  def lift_content(nil), do: []
  def lift_content(content) when is_binary(content), do: [%{"type" => "text", "text" => content}]
  def lift_content(content) when is_list(content), do: content
  def lift_content(content), do: [content]

  @doc """
  Reduces a raw block to the form its hash is taken over.

  Drops the non-identity keys at every depth and lifts nested bare-string
  content. Returns `{block_type, canonical}`.
  """
  @spec canonicalize(raw :: term()) :: {String.t(), map()}
  def canonicalize(raw) when is_map(raw) do
    canonical =
      raw
      # A dialect's outcome sidecar is observation metadata, never identity.
      |> Map.delete(ToolOutcome.key())
      |> Map.update("content", nil, &normalize_nested/1)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> strip()

    {block_type(raw), canonical}
  end

  def canonicalize(raw) when is_binary(raw) do
    {"text", %{"type" => "text", "text" => raw}}
  end

  # Anything the wire invents that is not a map or a string. Persisted rather
  # than rejected, so ingestion survives a format change.
  def canonicalize(raw), do: {"unknown", %{"type" => "unknown", "value" => inspect(raw)}}

  @doc """
  Hashes a canonical block within its section and role.

  Section and role are in the preimage because they are identity: the same text
  as a system block and as a user message are different components, and without
  them `content_blocks.role` would be last-writer-wins.
  """
  @spec hash(section :: Block.section(), role :: String.t() | nil, canonical :: map()) :: binary()
  def hash(section, role, canonical) do
    hash_encoded(section, role, Encoder.encode(canonical))
  end

  defp hash_encoded(section, role, encoded) do
    :crypto.hash(:sha256, [
      @preimage_prefix,
      Integer.to_string(@hash_version),
      "\n",
      Atom.to_string(section),
      "\n",
      role || "-",
      "\n",
      encoded
    ])
  end

  @doc """
  The hash sequence a prefix comparison runs over.

  Thinking blocks are excluded from **both** sides: `context_management`'s
  `clear_thinking` legitimately removes them from replayed history, so a
  request that dropped them is still a strict extension of one that had them.
  """
  @spec visible_hashes(blocks :: [Block.t()]) :: [binary()]
  def visible_hashes(blocks) do
    for %Block{prefix_visible: true, hash: hash} <- blocks, do: hash
  end

  @doc """
  The chained hashes of a visible sequence: element *k* commits to the first
  *k* block hashes, in order.

  So two requests share a prefix of length *k* exactly when their *k*-th
  chained hashes are equal, and a request's prefix parent is an earlier
  request whose **final** chained hash (its `visible_sequence_hash`, written at
  settlement) is one of this request's proper-prefix hashes. That turns "which
  earlier request is a strict prefix of this one" from reading candidates'
  block sequences into one indexed equality (`Ixway.Observe.PrefixGraph`).
  Domain-separated and versioned with the block hash, so a hash-version change
  can never make two different vocabularies' sequences compare equal.
  """
  @spec sequence_hashes(hashes :: [binary()]) :: [binary()]
  def sequence_hashes(hashes) do
    seed = :crypto.hash(:sha256, ["ixway.sequence.v", Integer.to_string(@hash_version)])

    {chain, _last} =
      Enum.map_reduce(hashes, seed, fn hash, previous ->
        next = :crypto.hash(:sha256, [previous, hash])
        {next, next}
      end)

    chain
  end

  @doc """
  A stable fingerprint of one section, for diagnosing *why* a prefix broke.

  `tools_change` and `system_change` are answered by comparing these rather
  than by re-walking both requests.
  """
  @spec fingerprint(blocks :: [Block.t()], section :: Block.section()) :: binary()
  def fingerprint(blocks, section) do
    hashes = for %Block{section: ^section, hash: hash} <- blocks, do: hash
    fingerprint_hashes(hashes)
  end

  @doc """
  `fingerprint/2` from one section's block hashes alone, in order: what a
  reader holding only stored hashes recomputes a recorded fingerprint from.
  """
  @spec fingerprint_hashes(hashes :: [binary()]) :: binary()
  def fingerprint_hashes(hashes),
    do:
      :crypto.hash(:sha256, ["ixway.section.v", Integer.to_string(@hash_version), "\n" | hashes])

  defp build(position, section, message_index, block_index, role, raw) do
    {block_type, canonical} = canonicalize(raw)
    text = extract_text(canonical)
    # Length and identity describe the same canonical bytes. Reuse the encoding
    # instead of walking the block a second time for its hash.
    encoded = canonical |> Encoder.encode() |> IO.iodata_to_binary()
    {image_w, image_h} = image_dims(raw)
    tool = tool_half(block_type, canonical, raw)

    %Block{
      position: position,
      section: section,
      message_index: message_index,
      block_index: block_index,
      role: role,
      block_type: block_type,
      hash: hash_encoded(section, role, encoded),
      # Measured on the canonical form, so a block's length cannot depend on
      # which wire representation happened to carry it.
      char_len: String.length(encoded),
      byte_len: byte_size(encoded),
      text_sha256: text && :crypto.hash(:sha256, text),
      call_sha256: call_signature(block_type, canonical),
      tool_name: tool_name(raw),
      tool: tool,
      invoked: invoked(block_type, role, canonical, tool),
      cache_control: raw_cache_control(raw),
      canonical: canonical,
      image_w: image_w,
      image_h: image_h,
      prefix_visible: block_type not in @thinking_types
    }
  end

  # Image dimensions, sniffed from the base64 payload while the bytes are in
  # hand — the earlier "exact" image formula almost never fired because it
  # only read dimensions the wire never carries. PNG, JPEG and GIF headers;
  # anything else stays nil and the block falls back to the char estimate.
  # Settlement-time work, never the request path.
  defp image_dims(%{"type" => "image", "source" => %{"type" => "base64", "data" => data}})
       when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> dims(bytes) || {nil, nil}
      :error -> {nil, nil}
    end
  end

  defp image_dims(_raw), do: {nil, nil}

  defp dims(
         <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _len::32, "IHDR", w::32, h::32, _rest::binary>>
       ),
       do: {w, h}

  defp dims(<<"GIF8", _version, ?a, w::16-little, h::16-little, _rest::binary>>), do: {w, h}
  defp dims(<<0xFF, 0xD8, rest::binary>>), do: jpeg_dims(rest)
  defp dims(_bytes), do: nil

  # Markers without a length payload (TEM, RSTn) are skipped bare; every
  # other segment carries its own length. SOF variants C0–CF except the
  # non-frame C4/C8/CC hold the frame header: precision byte, then height
  # and width, big-endian.
  @jpeg_standalone [0x01 | Enum.to_list(0xD0..0xD9)]
  @jpeg_sof Enum.to_list(0xC0..0xCF) -- [0xC4, 0xC8, 0xCC]

  # Padding 0xFF bytes between segments are legal and must be consumed
  # before the generic skip clause reads one as a marker with a garbage
  # length.
  defp jpeg_dims(<<0xFF, 0xFF, rest::binary>>), do: jpeg_dims(<<0xFF>> <> rest)

  defp jpeg_dims(<<0xFF, marker, rest::binary>>) when marker in @jpeg_standalone,
    do: jpeg_dims(rest)

  defp jpeg_dims(<<0xFF, marker, _len::16, _precision, h::16, w::16, _rest::binary>>)
       when marker in @jpeg_sof,
       do: {w, h}

  defp jpeg_dims(<<0xFF, _marker, len::16, rest::binary>>) when len >= 2 do
    payload = len - 2

    case rest do
      <<_skip::binary-size(^payload), remaining::binary>> -> jpeg_dims(remaining)
      _truncated -> nil
    end
  end

  # Anything else unparseable ends the scan with no answer rather than a
  # wrong one.
  defp jpeg_dims(_bytes), do: nil

  defp block_type(%{"type" => type}) when is_binary(type), do: type
  # A tool definition has no `type` on the wire; it is one by virtue of where
  # it sits, and the section is already in the preimage.
  defp block_type(%{"name" => name, "input_schema" => _schema}) when is_binary(name),
    do: "tool_def"

  defp block_type(_raw), do: "unknown"

  # A tool call's invocation is read once, with its tool half; any other
  # block is read on its own.
  defp invoked("tool_use", _role, _canonical, %{invoked: invoked}), do: invoked

  defp invoked(block_type, role, canonical, _tool),
    do: Invocations.of_block(block_type, role, canonical)

  # Provider-executed MCP calls store the qualified name the read side parses
  # (`ToolCalls.use_name/1`), so the metadata-only fallback rebuilds the same
  # row the content would.
  defp tool_name(%{"type" => type} = raw) when type in ["mcp_tool_use", "mcp_call"],
    do: ToolCalls.use_name(raw)

  defp tool_name(%{"type" => "web_search_call"} = raw), do: ToolCalls.use_name(raw)
  defp tool_name(%{"name" => name}) when is_binary(name), do: name
  defp tool_name(_raw), do: nil

  @doc """
  The tool half of one block (`ToolCalls.extract/2`), read from its canonical
  form so its digests are those of the bytes settlement stores, whichever
  path — settlement, stored content or a capture — reads it. Canonical form
  has dropped the dialect's outcome sidecar, which the hash must not see and
  the extractor still needs, so that alone is carried over from `raw`.
  """
  @spec tool_half(block_type :: String.t(), canonical :: map(), raw :: term()) :: map() | nil
  def tool_half(block_type, canonical, raw),
    do: ToolCalls.extract(block_type, with_outcome(canonical, raw))

  defp with_outcome(canonical, raw) when is_map(raw) do
    case Map.fetch(raw, ToolOutcome.key()) do
      {:ok, outcome} -> Map.put(canonical, ToolOutcome.key(), outcome)
      :error -> canonical
    end
  end

  defp with_outcome(canonical, _raw), do: canonical

  defp raw_cache_control(%{"cache_control" => cache_control}) when is_map(cache_control),
    do: cache_control

  defp raw_cache_control(_raw), do: nil

  # A tool call's identity with the provider's per-invocation id removed, so
  # two byte-identical calls collide where their block hashes cannot. The same
  # canonical map and encoder as `hash/3` minus one key, prefixed with the
  # block type so a use can never collide with a result.
  #
  # Deliberately exact: it is the first rung of a ladder whose later rungs are
  # `Ixway.Intel`'s, and an exact answer that is wrong is worse than no
  # answer, so the rung that cannot be wrong comes first.
  @doc """
  The signature of a canonical tool block, or `nil` for any other block type.

  Public because `mix ixway.call_signatures` recomputes it for blocks stored
  before the column existed, from their own retained content — the same
  canonical map, so the backfill is exact rather than reconstructed.
  """
  @spec call_signature(block_type :: String.t(), canonical :: map()) :: binary() | nil
  def call_signature("tool_use", canonical), do: signature("tool_use", canonical, "id")

  def call_signature("tool_result", canonical),
    do: signature("tool_result", canonical, "tool_use_id")

  def call_signature(_block_type, _canonical), do: nil

  defp signature(block_type, canonical, id_key) do
    :crypto.hash(:sha256, [
      @call_preimage_prefix,
      Integer.to_string(@hash_version),
      "\n",
      block_type,
      "\n",
      canonical |> Map.delete(id_key) |> Encoder.encode()
    ])
  end

  defp extract_text(%{"text" => text}) when is_binary(text), do: text
  defp extract_text(%{"thinking" => thinking}) when is_binary(thinking), do: thinking
  defp extract_text(_canonical), do: nil

  defp normalize_nested(nil), do: nil
  defp normalize_nested(content) when is_binary(content), do: lift_content(content)
  defp normalize_nested(content) when is_list(content), do: content
  defp normalize_nested(content), do: content

  defp strip(value) when is_map(value) do
    value
    |> Map.drop(@non_identity)
    |> Map.new(fn {key, inner} -> {key, strip(inner)} end)
  end

  defp strip(value) when is_list(value), do: Enum.map(value, &strip/1)
  defp strip(value), do: value
end
