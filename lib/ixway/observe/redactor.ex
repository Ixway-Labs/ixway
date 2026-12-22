defmodule Ixway.Observe.Redactor do
  @moduledoc """
  Structure-preserving, content-destroying redaction for captured traffic.

  The derivation layer is built against real Claude Code captures, because the
  whole point of the fixtures is that the wire format is real — synthetic
  traffic would test our idea of the format rather than the format. But real
  captures carry the operator's prompts, file contents, and shell commands, and
  this is an OSS repository.

  Redaction resolves that, and it has exactly four invariants. Breaking any of
  them leaves fixtures that still look right and no longer test anything:

    * **Byte length is preserved**, because L1 attribution estimates tokens
      from character length. A fixture whose blocks changed size would move
      every estimate.
    * **Identity is preserved.** The prefix graph is a comparison of block
      hashes across requests, so content repeated between two requests must
      stay repeated after redaction, and content that differed must stay
      different. Redaction is therefore a pure function of the input string.
    * **Whitespace is preserved**, so line structure survives. That keeps
      the text's shape (where lines and words break, and how long they are),
      though not its words.
    * **Schema is preserved**, because every parser downstream walks keys and
      dispatches on `type`. Values are what gets destroyed.

  Filler is expanded from a keyed hash of the *whole* string rather than per
  word. Per-word substitution would preserve length and identity just as well
  while leaving a substitution cipher that frequency analysis undoes.

  **The key is the secret.** Every function takes one, and the same key must
  be used across a whole export so repeated content stays repeated. Without a
  key the filler would be a public function of the original, so anyone could
  confirm a guessed value (a file path, a command, a short reply) by redacting
  the guess and comparing. `new_key/0` returns a random key; an export uses one
  per run and never writes it down.

  **Tool definitions keep their shape but not their text.** They are the
  largest stable high-reuse component in a session, precisely what L2
  `count_tokens` memoization targets, so their names, property names, types,
  enums and required lists survive. Their prose (`description`, `title` and
  example strings) is vendor- or operator-authored and becomes filler like any
  other text; identical definitions still redact identically under one key.
  **Structural keys** (`type`, `name`, `id`, `cache_control`, `role`, …) name
  the schema rather than carrying content.

  Note that byte length, not grapheme count, is what is held exact: non-ASCII
  content redacts to ASCII filler of the same byte length.

  **What is replaced.** Prose goes through `text/2`: every byte except space,
  tab, carriage return and newline becomes a lowercase letter or digit, so
  punctuation does not survive and decoded byte length does. `value/2` walks a
  decoded JSON value: maps, lists, numbers, booleans, null and the structural
  keys above stay as they are, and every other string goes through `text/2`.
  Identifiers keep their formatting: `identifier/2` maps a UUID to a stable
  UUID, hyphens included, and sends anything else through `text/2`; the JSON
  string in `metadata.user_id` is decoded, its values replaced by
  `identifier/2`, and re-encoded, so its JSON punctuation survives.

  **Fixture exports.** `mix ixway.export_fixtures` uses `request/2` for
  JSON request objects and `sse/2` for event streams. Other JSON bodies
  go through `value/2` and undecodable bodies through `text/2`. This also
  applies to individual frame payloads, except the `[DONE]` terminator.
  Each frame is written back as its `event:` and one `data:` field.
  Comments, `id:` and other fields are dropped and multi-line data is
  joined with newlines.
  """

  # Keys that name the schema rather than carrying content. `signature` is an
  # opaque Anthropic blob over thinking content — meaningless in isolation, and
  # keeping it exercises the provider-extension carriage path.
  @structural ~w(type name id index is_error tool_use_id cache_control signature
                 role stop_reason stop_sequence model media_type ttl)

  # Request fields that are routing or sampling knobs, not content.
  @request_passthrough ~w(model max_tokens stream thinking temperature top_p top_k
                          tool_choice context_management output_config anthropic_version
                          anthropic_beta service_tier)

  @whitespace ~c" \n\t\r"

  # A binary, not a charlist: `filler/2` indexes this once per output byte,
  # and `Enum.at/2` walked half a 36-element list every time.
  alias Ixway.Dialect.SSE

  @alphabet "abcdefghijklmnopqrstuvwxyz0123456789"
  @alphabet_size byte_size(@alphabet)

  @key_bytes 32

  @typedoc "A per-export secret; see `new_key/0`."
  @type key :: <<_::256>>

  @doc "A fresh random key for one export. Never persist it."
  @spec new_key() :: key()
  def new_key, do: :crypto.strong_rand_bytes(@key_bytes)

  @doc """
  Redacts a decoded request body, preserving tool definitions and the routing
  and sampling knobs.
  """
  @spec request(body :: map(), key :: key()) :: map()
  def request(body, key) when is_map(body) and byte_size(key) == @key_bytes do
    Map.new(body, fn
      {"tools", tools} when is_list(tools) -> {"tools", Enum.map(tools, &tool(&1, key))}
      {"metadata", metadata} -> {"metadata", metadata(metadata, key)}
      {field, value} when field in @request_passthrough -> {field, value}
      {field, value} -> {field, value(value, key)}
    end)
  end

  # A tool definition's prose: everything else in it is schema.
  @tool_prose ~w(description title examples)

  @doc """
  Redacts a tool definition's prose under `key`, keeping its name and schema:
  property names, `type`, `enum`, `required`, `format` and nesting.
  """
  @spec tool(definition :: term(), key :: key()) :: term()
  def tool(map, key) when is_map(map) do
    Map.new(map, fn
      # A property *named* `title` or `description` holds a schema map; only
      # string or list values under these keys are prose.
      {field, inner} when field in @tool_prose and (is_binary(inner) or is_list(inner)) ->
        {field, value(inner, key)}

      {field, inner} ->
        {field, tool(inner, key)}
    end)
  end

  def tool(list, key) when is_list(list), do: Enum.map(list, &tool(&1, key))
  def tool(other, _key), do: other

  @doc """
  Recursively redacts a decoded JSON value: strings are replaced, structural
  keys pass through, and everything else keeps its shape.
  """
  @spec value(value :: term(), key :: key()) :: term()
  def value(map, key) when is_map(map) do
    Map.new(map, fn {field, inner} ->
      if field in @structural, do: {field, inner}, else: {field, value(inner, key)}
    end)
  end

  def value(list, key) when is_list(list), do: Enum.map(list, &value(&1, key))
  def value(binary, key) when is_binary(binary), do: text(binary, key)
  def value(other, _key), do: other

  @doc """
  Replaces a string with deterministic filler of the same byte length, keeping
  whitespace where it was.
  """
  @spec text(binary :: binary(), key :: key()) :: binary()
  def text("", _key), do: ""

  def text(binary, key) when is_binary(binary) and byte_size(key) == @key_bytes do
    weave(binary, filler(key, binary, byte_size(binary)), <<>>)
  end

  @doc """
  Replaces an identifier with a stable stand-in of the same shape — a UUID for
  a UUID, and a same-length string for anything else.

  Stability across the corpus is what keeps a redacted session a session: every
  capture asserting the same original id still asserts one shared replacement.
  """
  @spec identifier(value :: term(), key :: key()) :: term()
  def identifier(binary, key) when is_binary(binary) do
    case Ecto.UUID.cast(binary) do
      {:ok, _uuid} -> stable_uuid(key, binary)
      :error -> text(binary, key)
    end
  end

  def identifier(other, _key), do: other

  # Claude Code asserts identity inside `metadata.user_id` as a JSON *string*.
  # It has to stay parseable, or the fixture stops exercising the
  # secondary-assertion path, while the device and account ids stop
  # identifying anyone.
  defp metadata(%{"user_id" => user_id} = metadata, key) when is_binary(user_id) do
    replacement =
      case Jason.decode(user_id) do
        {:ok, decoded} when is_map(decoded) ->
          decoded
          |> Map.new(fn {field, inner} -> {field, identifier(inner, key)} end)
          |> Jason.encode!()

        _ ->
          identifier(user_id, key)
      end

    %{metadata | "user_id" => replacement}
  end

  defp metadata(other, key), do: value(other, key)

  defp stable_uuid(key, seed) do
    <<raw::binary-16, _rest::binary>> = :crypto.mac(:hmac, :sha256, key, ["uuid", seed])
    {:ok, uuid} = Ecto.UUID.load(raw)
    uuid
  end

  # `input_json_delta` streams a tool call's arguments as JSON *fragments*, and
  # a fragment is not valid JSON on its own — so redacting one in isolation
  # destroys the structure and the tool input no longer reassembles into a map.
  # It has to be redacted where the whole stream is visible: join the fragments
  # per block, redact the decoded object, re-encode, and re-fragment. Frame
  # count is preserved so multi-fragment reassembly is still exercised; the
  # byte boundaries move, which nothing depends on.
  #
  # Streamed `text` and `thinking` deltas get the same treatment for a different
  # reason: redacting each short delta on its own would make every delta a
  # separately guessable value. Each block's deltas are joined, redacted once,
  # and sliced back at the original byte offsets — redaction preserves byte
  # length and emits ASCII, so every delta keeps its size.
  @streamed_text ~w(text thinking)

  @doc """
  Redacts a server-sent event stream under `key`, frame by frame.

  Tool-call argument fragments and streamed text are redacted per content
  block rather than per frame; see the comments above.
  """
  @spec sse(body :: binary(), key :: key()) :: binary()
  def sse(body, key) when is_binary(body) and byte_size(key) == @key_bytes do
    events = SSE.parse_json(body)
    replacements = Map.merge(tool_input_fragments(events, key), text_fragments(events, key))

    {frames, _consumed} =
      Enum.map_reduce(events, %{}, fn event, consumed ->
        redact_frame(event, consumed, replacements, key)
      end)

    Enum.join(frames)
  end

  defp redact_frame(%{event: event, data: "[DONE]"}, consumed, _replacements, _key),
    do: {frame(event, "[DONE]"), consumed}

  defp redact_frame(%{event: event, json: nil, data: data}, consumed, _replacements, key) do
    payload =
      case Jason.decode(data) do
        {:ok, decoded} -> Jason.encode!(value(decoded, key))
        {:error, _} -> text(data, key)
      end

    {frame(event, payload), consumed}
  end

  defp redact_frame(%{event: event, json: json} = raw, consumed, replacements, key) do
    case streamed_field(json) do
      nil ->
        {frame(event, Jason.encode!(value(json, key))), consumed}

      {index, field} ->
        slot = {index, field}
        position = Map.get(consumed, slot, 0)
        fragment = replacements |> Map.get(slot, []) |> Enum.at(position, "")

        # Redact the frame *first*, then inject — the fragment is already
        # redacted, and running it through again would re-redact it as prose,
        # which is exactly the destruction this path exists to avoid.
        json = json |> value(key) |> put_in(["delta", field], fragment)

        {frame(raw.event, Jason.encode!(json)), Map.put(consumed, slot, position + 1)}
    end
  end

  defp streamed_field(%{"type" => "content_block_delta", "index" => index, "delta" => delta})
       when is_map(delta) do
    Enum.find_value(["partial_json" | @streamed_text], fn field ->
      if is_binary(delta[field]), do: {index, field}
    end)
  end

  defp streamed_field(_json), do: nil

  defp block_fragments(events, field) do
    events
    |> Enum.reduce(%{}, fn
      %{json: %{"index" => index, "delta" => %{^field => fragment}}}, acc
      when is_binary(fragment) ->
        Map.update(acc, index, [fragment], &[fragment | &1])

      _event, acc ->
        acc
    end)
    |> Map.new(fn {index, reversed} -> {index, Enum.reverse(reversed)} end)
  end

  defp tool_input_fragments(events, key) do
    events
    |> block_fragments("partial_json")
    |> Map.new(fn {index, fragments} ->
      redacted = fragments |> Enum.join() |> redact_tool_input(key)
      {{index, "partial_json"}, refragment(redacted, length(fragments))}
    end)
  end

  defp text_fragments(events, key) do
    for field <- @streamed_text,
        {index, fragments} <- block_fragments(events, field),
        into: %{} do
      redacted = fragments |> Enum.join() |> text(key)
      {{index, field}, slice_at(redacted, Enum.map(fragments, &byte_size/1))}
    end
  end

  defp slice_at(_binary, []), do: []

  defp slice_at(binary, [size | sizes]) do
    <<head::binary-size(^size), rest::binary>> = binary
    [head | slice_at(rest, sizes)]
  end

  defp redact_tool_input(joined, key) do
    case Jason.decode(joined) do
      {:ok, decoded} -> Jason.encode!(value(decoded, key))
      # A stream cut mid-argument leaves an undecodable fragment. Prose
      # redaction is the honest fallback — it will not reassemble, and neither
      # did the original.
      _partial -> text(joined, key)
    end
  end

  defp refragment(binary, 1), do: [binary]

  defp refragment(binary, count) do
    graphemes = String.graphemes(binary)
    per = max(div(length(graphemes), count), 1)

    chunks = graphemes |> Enum.chunk_every(per) |> Enum.map(&Enum.join/1)

    case length(chunks) do
      n when n > count ->
        {keep, overflow} = Enum.split(chunks, count - 1)
        keep ++ [Enum.join(overflow)]

      n ->
        chunks ++ List.duplicate("", count - n)
    end
  end

  defp frame(nil, data), do: "data: #{data}\n\n"
  defp frame(event, data), do: "event: #{event}\ndata: #{data}\n\n"

  defp weave(<<>>, _filler, acc), do: acc

  defp weave(<<char, rest::binary>>, filler, acc) when char in @whitespace do
    weave(rest, filler, <<acc::binary, char>>)
  end

  defp weave(<<_char, rest::binary>>, <<replacement, filler::binary>>, acc) do
    weave(rest, filler, <<acc::binary, replacement>>)
  end

  # Counter-mode keyed-hash expansion, mapped into an alphabet that never needs
  # JSON escaping — so a redacted body re-encodes without the escape sequences
  # of the original changing its size.
  defp filler(key, seed, size) do
    0
    |> Stream.iterate(&(&1 + 1))
    |> Stream.map(&:crypto.mac(:hmac, :sha256, key, ["text", seed, <<&1::32>>]))
    |> Enum.reduce_while(<<>>, fn block, acc ->
      acc = <<acc::binary, block::binary>>
      if byte_size(acc) >= size, do: {:halt, acc}, else: {:cont, acc}
    end)
    |> binary_part(0, size)
    |> :binary.bin_to_list()
    |> Enum.map(&:binary.at(@alphabet, rem(&1, @alphabet_size)))
    |> :erlang.list_to_binary()
  end
end
