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

  Filler is expanded from one keyed hash of the *whole* string rather than per
  word. Per-word substitution would preserve length and identity just as well
  while leaving a substitution cipher that frequency analysis undoes.

  **The key is the secret.** Every function takes one, and the same key must
  be used across a whole export so repeated content stays repeated. Without a
  key the filler would be a public function of the original, so anyone could
  confirm a guessed value (a file path, a command, a short reply) by redacting
  the guess and comparing. `new_key/0` returns a random key; an export uses one
  per run and never writes it down.

  **Masking is the default.** `value/2` and `request/2` walk a decoded body
  from its root, and a string or number stays only where
  `Ixway.Observe.Redactor.Positions` recognizes the field *for the object it is
  in* and accepts the value there. Anything else is masked, and so is
  everything nested under it, so `name`, `id`, `type` or `role` inside tool
  input, `user` or `metadata` is content like any other. Booleans and null are
  always kept.

  **Tool definitions keep their shape but not their text.** They are the
  largest stable high-reuse component in a session, precisely what L2
  `count_tokens` memoization targets, so their names, property names, types,
  `enum`, `const` and `required` values, `$ref` JSON pointers, known `format`
  names and numeric limits survive. A structured-output schema keeps the same
  except `enum` and `const`, which there describe the answer. The prose of both
  (`description`, `title`, `default`, `pattern` and examples) is vendor- or
  operator-authored and becomes filler like any other text; identical
  definitions still redact identically under one key.

  Note that byte length, not grapheme count, is what is held exact: non-ASCII
  content redacts to ASCII filler of the same byte length. Short ids and masked
  keys, which are padded, are the exception.

  **What replaces a value.**

    * A string goes through `text/2`: every byte except space, tab, carriage
      return and newline becomes a lowercase letter or digit, so punctuation
      does not survive and decoded byte length does.
    * A number gets new digits. An integer keeps its sign and digit count, and
      only a lone digit can become zero; a float stays a float, without its
      exponent. Two short numbers, like two very short strings, can end up
      equal.
    * A provider id keeps its known prefix, such as `toolu_` or `resp_ixway_`,
      and the rest is masked, at 16 bytes or more so that short ids stay
      distinct. Equal ids stay equal. A signature is masked like text.
    * An object key stays if it reads like a field name (letters, digits, `_`,
      `$` and `-`, up to 64 bytes) and isn't shaped like a credential, a UUID
      or another opaque identifier (`Ixway.Observe.Redactor.Names`). Otherwise
      it is masked as text, padded to at least 16 bytes. Property and
      definition names in a schema follow the same rule, and so do the
      `required` and `$ref` entries that repeat them.
    * `path/2` keeps a request path, treats query parameter names like object
      keys and masks every parameter value.
    * Identifiers outside a body keep their formatting: `identifier/2` maps a
      UUID to a stable UUID, hyphens included, and sends anything else through
      `text/2`; the JSON string in `metadata.user_id` is decoded, its values
      replaced by `identifier/2`, and re-encoded, so its JSON punctuation
      survives.

  What is kept can still name someone: a tool, a property, an enum value or a
  model is whatever its author called it. Review an export before publishing.

  **Fixture exports.** `mix ixway.export_fixtures` uses `request/2` for
  JSON requests, `sse/2` for event streams and `value/2` for other JSON
  bodies. Undecodable bodies go through `text/2`. The last two also apply
  to individual frame payloads, except the `[DONE]` terminator.
  Each frame is written back as its `event:`, masked unless a protocol
  defines that name, and a `data:` field for each line of its data, so a
  reader gets the same lines back. JSON data is re-encoded on one line.
  Comments, `id:` and other fields are dropped.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Redactor.{Names, Positions}

  @whitespace ~c" \n\t\r"

  # A binary, not a charlist: `filler/2` indexes this once per output byte,
  # and `Enum.at/2` walked half a 36-element list every time.
  @alphabet "abcdefghijklmnopqrstuvwxyz0123456789"
  @alphabet_size byte_size(@alphabet)

  @key_bytes 32

  @typedoc "A per-export secret; see `new_key/0`."
  @type key :: <<_::256>>

  @doc "A fresh random key for one export. Never persist it."
  @spec new_key() :: key()
  def new_key, do: :crypto.strong_rand_bytes(@key_bytes)

  @doc """
  Redacts a decoded request body. Lists are redacted as lists of requests.
  """
  @spec request(body :: term(), key :: key()) :: term()
  def request(body, key) when byte_size(key) == @key_bytes, do: walk(body, {:each, :request}, key)

  @doc """
  Redacts a decoded JSON value whose kind isn't known in advance: a response, a
  stream event, a content block or a request, or a list of any of them.
  """
  @spec value(value :: term(), key :: key()) :: term()
  def value(list, key) when is_list(list), do: Enum.map(list, &value(&1, key))

  def value(value, key) when byte_size(key) == @key_bytes,
    do: walk(value, Positions.root(value), key)

  # Masking is the default. A value stays only where `Positions` lists its
  # field for the object it sits in and accepts the value itself; everything
  # below an unlisted field walks as `:mask`, which lists nothing.
  defp walk(list, {:each, spec}, key) when is_list(list), do: Enum.map(list, &walk(&1, spec, key))
  defp walk(other, {:each, spec}, key), do: walk(other, spec, key)
  defp walk(list, _spec, key) when is_list(list), do: Enum.map(list, &walk(&1, :mask, key))
  defp walk(map, :metadata, key) when is_map(map), do: metadata(map, key)

  # The author chose these names, even where one is spelled like a keyword.
  defp walk(map, {:named, spec}, key) when is_map(map),
    do: Map.new(map, fn {name, inner} -> {schema_name(name, key), walk(inner, spec, key)} end)

  defp walk(map, spec, key) when is_map(map) do
    Map.new(map, fn {field, inner} ->
      # A name the table lists needs no look at its shape, and in a stream of
      # small events nearly every name is one.
      name = if Positions.listed?(spec, map, field), do: field, else: field_name(field, key)
      {name, walk(inner, Positions.field(spec, map, field), key)}
    end)
  end

  defp walk(leaf, _spec, _key) when is_boolean(leaf) or is_nil(leaf), do: leaf
  defp walk(id, :id, key) when is_binary(id), do: id(id, key)
  defp walk(name, :property, key) when is_binary(name), do: schema_name(name, key)

  defp walk(reference, :pointer, key) when is_binary(reference) do
    case Names.pointer(reference) do
      {:ok, names} -> Enum.join(["#" | Enum.map(names, &schema_name(&1, key))], "/")
      :error -> text(reference, key)
    end
  end

  defp walk(leaf, spec, key) do
    cond do
      Positions.keep?(spec, leaf) -> leaf
      is_binary(leaf) -> text(leaf, key)
      true -> number(leaf, key)
    end
  end

  # Tool input can use content as a key: a question, a path, a token.
  defp field_name(field, key),
    do: if(Names.field?(field), do: field, else: masked_name(field, key))

  # `properties`, `$defs`, `required` and `$ref` name the same things, so all of
  # them follow this one rule and still match each other when masked.
  defp schema_name(name, key),
    do: if(Names.schema?(name), do: name, else: masked_name(name, key))

  # Masked names and ids are at least 16 bytes long, because two short ones
  # could redact to the same filler: one of two fields would then be lost, or
  # two tool calls would share a result.
  @distinct_bytes 16

  defp masked_name(name, key), do: name |> String.pad_trailing(@distinct_bytes, "\0") |> text(key)

  # The filler comes from the whole id, prefix included, so equal ids stay
  # equal wherever they appear.
  defp id("", _key), do: ""

  defp id(id, key) do
    prefix = Positions.id_prefix(id)
    kept = byte_size(prefix)
    padded = String.pad_trailing(id, kept + @distinct_bytes, "\0")
    <<_prefix::binary-size(^kept), rest::binary>> = text(padded, key)
    prefix <> rest
  end

  # Token ids, embeddings and logprob bytes spell out text as numbers, and tool
  # input holds phone and account numbers. The replacement keeps an integer's
  # sign and digit count, and stays a float for a float.
  defp number(integer, key) when is_integer(integer) do
    integer |> Integer.to_string() |> digits(key) |> String.to_integer()
  end

  defp number(float, key) when is_float(float) do
    [mantissa | _exponent] = float |> Float.to_string() |> String.split("e")
    mantissa |> digits(key) |> String.to_float()
  end

  defp digits(literal, key) do
    mac = :crypto.mac(:hmac, :sha256, key, ["number", literal])
    random = mac |> :binary.copy(div(byte_size(literal), byte_size(mac)) + 1)

    literal
    |> :binary.bin_to_list()
    |> Enum.zip_with(:binary.bin_to_list(random), fn
      char, byte when char in ?0..?9 -> ?0 + rem(byte, 10)
      sign_or_point, _byte -> sign_or_point
    end)
    |> List.to_string()
    |> lead(literal)
  end

  # A leading zero would shorten an integer and could cost it its sign, so only
  # a lone digit can become zero.
  defp lead(<<?-, rest::binary>>, <<?-, literal::binary>>), do: "-" <> lead(rest, literal <> "0")

  defp lead(<<?0, rest::binary>>, <<_digit, next, _::binary>>) when next in ?0..?9,
    do: "1" <> rest

  defp lead(digits, _literal), do: digits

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
  Masks the query string of a request path. The path itself stays. Parameters
  keep their order, a name follows the rule for object keys, and every value
  is masked, at the length it has once decoded.
  """
  @spec path(path :: String.t() | nil, key :: key()) :: String.t() | nil
  def path(nil, _key), do: nil

  def path(path, key) when is_binary(path) do
    case String.split(path, "?", parts: 2) do
      [path] -> path
      [path, query] -> path <> "?" <> query(query, key)
    end
  end

  defp query(query, key) do
    query
    |> String.split("&")
    |> Enum.map_join("&", fn parameter ->
      case parameter |> String.split("=", parts: 2) |> Enum.map(&decode/1) do
        [name] -> encode(field_name(name, key))
        [name, value] -> encode(field_name(name, key)) <> "=" <> encode(text(value, key))
      end
    end)
  end

  # Filler needs no encoding, but whitespace in the original is kept.
  defp encode(masked), do: URI.encode_www_form(masked)

  defp decode(part) do
    URI.decode_www_form(part)
  rescue
    ArgumentError -> part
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
  defp metadata(metadata, key) do
    Map.new(metadata, fn
      {"user_id", user_id} when is_binary(user_id) -> {"user_id", user_id(user_id, key)}
      {field, inner} -> {field_name(field, key), walk(inner, :mask, key)}
    end)
  end

  defp user_id(user_id, key) do
    case Jason.decode(user_id) do
      {:ok, decoded} when is_map(decoded) ->
        decoded
        |> Map.new(fn
          {field, inner} when is_binary(inner) -> {field_name(field, key), identifier(inner, key)}
          {field, inner} -> {field_name(field, key), walk(inner, :mask, key)}
        end)
        |> Jason.encode!()

      _ ->
        identifier(user_id, key)
    end
  end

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
  #
  # A signature is joined the same way, so that one sent in pieces still equals
  # the signature its block carries when the client replays it.
  @streamed_text ~w(text thinking signature)

  @doc """
  Redacts a server-sent event stream under `key`, frame by frame.

  Anthropic's tool-call argument fragments and streamed text are redacted per
  content block rather than per frame; see the comments above. Every other
  dialect's deltas are redacted frame by frame, so equal deltas get equal
  filler and a tool call's streamed arguments don't reassemble into JSON.
  """
  @spec sse(body :: binary(), key :: key()) :: binary()
  def sse(body, key) when is_binary(body) and byte_size(key) == @key_bytes do
    events = SSE.parse_json(body)
    replacements = Map.merge(tool_input_fragments(events, key), text_fragments(events, key))

    {frames, _unused} =
      Enum.map_reduce(events, replacements, &redact_frame(&1, &2, key))

    Enum.join(frames)
  end

  defp redact_frame(%{data: "[DONE]"} = raw, replacements, key),
    do: {frame(event_name(raw, key), "[DONE]"), replacements}

  defp redact_frame(%{json: nil, data: data} = raw, replacements, key) do
    payload =
      case Jason.decode(data) do
        {:ok, decoded} -> Jason.encode!(value(decoded, key))
        {:error, _} -> text(data, key)
      end

    {frame(event_name(raw, key), payload), replacements}
  end

  defp redact_frame(%{json: json} = raw, replacements, key) do
    case streamed_field(json) do
      nil ->
        {frame(event_name(raw, key), Jason.encode!(value(json, key))), replacements}

      {index, field} ->
        # Each frame takes the next fragment of its block.
        {fragment, replacements} =
          Map.get_and_update!(replacements, {index, field}, fn [next | rest] -> {next, rest} end)

        # Redact the frame *first*, then inject — the fragment is already
        # redacted, and running it through again would re-redact it as prose,
        # which is exactly the destruction this path exists to avoid.
        json = json |> value(key) |> put_in(["delta", field], fragment)

        {frame(event_name(raw, key), Jason.encode!(json)), replacements}
    end
  end

  defp event_name(%{event: nil}, _key), do: nil

  defp event_name(%{event: event}, key),
    do: if(Positions.event?(event), do: event, else: text(event, key))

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
      {:ok, decoded} -> decoded |> walk(:mask, key) |> Jason.encode!()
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

  # A reader joins an event's `data:` fields with newlines and ignores a line
  # without a field name, so each line of the data needs its own field. A value
  # that ends in a bare carriage return would merge with a plain newline into
  # one CRLF; ending the frame's lines with CRLF keeps the two apart.
  defp frame(event, data) do
    fields = data |> String.split("\n") |> Enum.map(&"data: #{&1}")
    fields = if event, do: ["event: #{event}" | fields], else: fields
    line_end = if Enum.any?(fields, &String.contains?(&1, "\r")), do: "\r\n", else: "\n"

    Enum.map_join(fields, &(&1 <> line_end)) <> line_end
  end

  defp weave(<<>>, _filler, acc), do: acc

  defp weave(<<char, rest::binary>>, filler, acc) when char in @whitespace do
    weave(rest, filler, <<acc::binary, char>>)
  end

  defp weave(<<_char, rest::binary>>, <<replacement, filler::binary>>, acc) do
    weave(rest, filler, <<acc::binary, replacement>>)
  end

  # The string is hashed once, into a key of its own, and that key is expanded
  # in counter mode, so the work grows with the length rather than its square.
  # Every byte of the string still decides every byte of the filler. The
  # alphabet never needs JSON escaping, so a redacted body re-encodes without
  # the escape sequences of the original changing its size.
  defp filler(key, seed, size) do
    seed_key = :crypto.mac(:hmac, :sha256, key, ["text", seed])
    blocks = div(size + @key_bytes - 1, @key_bytes)

    stream =
      for block <- 0..(blocks - 1)//1,
          into: <<>>,
          do: :crypto.mac(:hmac, :sha256, seed_key, <<block::32>>)

    for <<byte <- stream>>, into: <<>>, do: <<:binary.at(@alphabet, rem(byte, @alphabet_size))>>
  end
end
