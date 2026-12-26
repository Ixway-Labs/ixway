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
    * A tool call's `arguments`, which are JSON inside a string, are decoded,
      masked like any other tool input and encoded again, so they still parse.
      Their length can change a little, because spacing outside the values goes
      and an escaped character becomes one letter. Arguments that aren't a JSON
      object or list go through `text/2`.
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
  bodies. `sse/2` masks a text sent in pieces as one text
  (`Ixway.Observe.Redactor.Deltas`). Undecodable bodies go through `text/2`. The last two also apply
  to individual frame payloads, except the `[DONE]` terminator.
  Each frame is written back as its `event:`, masked unless a protocol
  defines that name, and a `data:` field for each line of its data, so a
  reader gets the same lines back. JSON data is re-encoded on one line.
  Comments, `id:` and other fields are dropped.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Redactor.{Deltas, Names, Positions}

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
  stream event, a content block or a request, or a list of any of them. The
  token fields of a reply are emptied, as they are in a stream.

  Gemini sends a stream as one JSON list unless the client asks for events, so a
  list with Gemini replies in it is masked as a stream.
  """
  @spec value(value :: term(), key :: key()) :: term()
  def value(list, key) when is_list(list) and byte_size(key) == @key_bytes do
    if Enum.any?(list, &match?(%{"candidates" => _}, &1)),
      do: list |> Deltas.mask(&whole(&1, &2, key)) |> decoded(key),
      else: Enum.map(list, &value(&1, key))
  end

  def value(value, key) when byte_size(key) == @key_bytes,
    do: value |> Deltas.without_tokens() |> decoded(key)

  defp decoded(list, key) when is_list(list), do: Enum.map(list, &decoded(&1, key))
  defp decoded(value, key), do: walk(value, Positions.root(value), key)

  # Masking is the default. A value stays only where `Positions` lists its
  # field for the object it sits in and accepts the value itself; everything
  # below an unlisted field walks as `:mask`, which lists nothing. A piece of
  # a streamed text comes here masked already.
  defp walk({:masked, piece}, _spec, _key), do: piece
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
  defp walk(json, :arguments, key) when is_binary(json), do: arguments(json, key)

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

  @doc """
  Redacts a server-sent event stream under `key`, frame by frame.

  A text sent in pieces is masked whole and cut back into pieces, so equal
  deltas get different filler, a tool call's streamed arguments join into JSON
  again, and an event that repeats the text at the end matches its deltas.
  `Ixway.Observe.Redactor.Deltas` says how pieces are matched up, and when a
  damaged stream has its arguments masked as text instead. A frame that isn't
  JSON is masked as text.
  """
  @spec sse(body :: binary(), key :: key()) :: binary()
  def sse(body, key) when is_binary(body) and byte_size(key) == @key_bytes do
    events = SSE.parse_json(body)
    payloads = events |> Enum.map(&payload/1) |> Deltas.mask(&whole(&1, &2, key))

    Enum.zip_with(events, payloads, fn event, payload ->
      frame(event_name(event, key), data(payload, key))
    end)
    |> Enum.join()
  end

  @doc """
  Whether `sse/2` masks tool arguments in `body` as text because the stream is
  damaged or cut short, so that they don't parse.
  """
  @spec unreadable_arguments?(body :: binary()) :: boolean()
  def unreadable_arguments?(body) when is_binary(body),
    do: body |> SSE.parse_json() |> Enum.map(&payload/1) |> Deltas.unreadable_arguments?()

  defp payload(%{data: "[DONE]"}), do: :done
  defp payload(%{json: json}) when is_map(json), do: json

  defp payload(%{data: data}) do
    case Jason.decode(data) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> {:opaque, data}
    end
  end

  defp data(:done, _key), do: "[DONE]"
  defp data({:opaque, data}, key), do: text(data, key)
  defp data(json, key), do: json |> decoded(key) |> Jason.encode!()

  defp whole(:text, text, key), do: text(text, key)
  defp whole(:arguments, json, key), do: arguments(json, key)

  defp event_name(%{event: nil}, _key), do: nil

  defp event_name(%{event: event}, key),
    do: if(Positions.event?(event), do: event, else: text(event, key))

  # A tool call's arguments are JSON inside a string. They are masked as the
  # value they encode, so they still parse. A stream cut in the middle leaves
  # some that don't, and those are masked as text: they won't parse, and
  # neither did the original.
  defp arguments(json, key) do
    case Jason.decode(json) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        decoded |> walk(:mask, key) |> Jason.encode!()

      _other ->
        text(json, key)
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
