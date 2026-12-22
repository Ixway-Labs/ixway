defmodule Ixway.Chat.Canonical do
  @moduledoc """
  The Anthropic block vocabulary every dialect projects *up* to, as functions
  rather than as three private copies of the same rewrite.

  `Ixway.Chat.Request` declares that vocabulary canonical and ADR-0112
  established where the projection runs: at ingress, once, so a reader is
  correct for every dialect by construction rather than by coincidence. That
  ADR finished the job for tool *definitions* and named the principle —
  "two readers disagreeing about a shape is closed by removing the second
  shape, not by teaching the reader". It left two shapes standing:

  * **A tool call on the wire.** Chat Completions carries it as a sibling
    `tool_calls` array on the assistant message and its answer as a
    `role: "tool"` message. Anthropic carries both *inside* `content`, as
    `tool_use` and `tool_result` blocks. Every reader of a tool round trip —
    `Ixway.Observe.Blocks.walk/1`, `Ixway.Observe.ToolCalls.extract/2`, the
    message projection inside `Ixway.Egress.ReqLLM` — reads the Anthropic
    spelling, so on a Chat body they each read nothing: the assistant turn hashed as
    an empty text block, the result hashed as opaque text with its
    `tool_call_id` discarded, and the translation path dropped both and
    counted an `:unknown_block` loss (ADR-0113).
  * **Two spellings of a tool definition.** ADR-0112 normalized each inside
    its own dialect's `parse_request/1`, which fixed egress and left the
    observation plane — which reads the raw body, not the struct — reading
    `{"type": "function", "function": {…}}` as a block with no `tool_name`
    at all.

  ## Total, and the identity on an Anthropic body

  `body/1` is applied unconditionally to every `messages`-shaped body, and
  that is the point: the OpenAI-only shapes are *disjoint* from Anthropic's.
  A message-level `tool_calls` key, a `role: "tool"` message and a
  `function`-wrapped tool definition cannot appear in an Anthropic body, so
  on one this module returns what it was given, byte for byte, and no caller
  needs a dialect flag or a shape predicate to decide whether to project.
  That disjointness is what lets three readers share one projection without
  the three-guards drift ADR-0075 warns about — there is no guard.

  ## One wire item, one message

  A `tool_calls` array of three becomes one assistant message holding three
  `tool_use` blocks, because that is one wire message; three `role: "tool"`
  answers become three user messages, because that is three. Anthropic would
  have carried those three results in a single user message, and merging them
  here would read better — but `Ixway.Dialect.Responses.block_sections/1`
  does not merge either, and a projection that agrees with the wire's own
  framing is one an operator can check against a capture. The thread reads
  the same; only the message count differs.

  ## Hash parity with the response side is a property of this module

  `Ixway.Observe.Replay.OpenAIChat` assembles the *same* call from the
  response bytes, and `Ixway.Observe.Blocks.walk_response/1` hashes it as
  `(:messages, "assistant", …)` so that a block and its replayed copy are one
  row. That only holds if both sides build the same map, which is why
  `tool_use_block/1` is public and the replayer calls it rather than
  spelling the block out a second time. ADR-0094 deferred wiring the Chat
  replayer into shared observation until this parity existed; ADR-0113 is the
  decision that it now does, and `Ixway.Observe.ReplayOpenAITest` asserts it on
  both the JSON and the SSE path.
  """

  @doc """
  Projects a decoded request body's `messages` and `tools` into the canonical
  vocabulary, leaving every other key — and every already-canonical value —
  exactly as it was.

  Only keys the body actually states are touched, so a body without `tools`
  does not gain one: the observation plane hashes key sets, and inventing an
  absent section would change a request's identity.
  """
  @spec body(body :: map()) :: map()
  def body(%{} = body) do
    body
    |> update_present("messages", &messages/1)
    |> update_present("tools", &tools_in_place/1)
  end

  @doc """
  Projects a wire message list.

  `List.wrap/1` first, deliberately: that is what both readers did to this
  value before, so a malformed `messages` — absent, or an object — keeps
  reaching the walk exactly as it used to rather than changing shape as a side
  effect of this projection.
  """
  @spec messages(messages :: term()) :: [term()]
  def messages(messages), do: messages |> List.wrap() |> Enum.map(&message/1)

  @doc """
  Projects one wire message.

  The two OpenAI shapes are rewritten; anything else is returned unchanged,
  including a message this module does not recognize. An unrecognized message
  is not an error — the open-list rule `Ixway.Observe.Blocks` states for
  blocks applies to messages too, and a format change must not take
  ingestion down for the traffic behind it.
  """
  @spec message(message :: term()) :: term()
  def message(%{"role" => "tool"} = message) do
    id = message["tool_call_id"] || message["id"]

    block =
      %{"type" => "tool_result", "tool_use_id" => id, "content" => message["content"]}
      |> drop_nils()

    message
    |> Map.drop(["tool_call_id"])
    |> Map.merge(%{"role" => "user", "content" => [block]})
  end

  def message(%{"tool_calls" => calls} = message) when is_list(calls) do
    content = text_blocks(message["content"]) ++ Enum.map(calls, &tool_use_block/1)

    message
    |> Map.drop(["tool_calls"])
    |> Map.put("content", content)
  end

  def message(message), do: message

  @doc """
  One OpenAI `tool_calls` entry as a `tool_use` block.

  Public because `Ixway.Observe.Replay.OpenAIChat` builds the same block from
  the response side and the two must be identical for a call and its replay
  to hash to one row. `arguments` arrive as a JSON *string* on the wire and
  are decoded, because `tool_use.input` is an object everywhere else in the
  system — `Ixway.Observe.ToolCalls` reads paths inside it, and a string
  would make every spawn brief unreachable.
  """
  @spec tool_use_block(call :: term()) :: map()
  def tool_use_block(%{"function" => %{} = function} = call) do
    drop_nils(%{
      "type" => "tool_use",
      "id" => call["id"],
      "name" => function["name"],
      "input" => decode_arguments(function["arguments"])
    })
  end

  # A `tool_calls` entry that states neither shape is carried verbatim rather
  # than guessed at, so it is still hashed, still sized, and still visible in
  # a capture — the same degradation `Blocks.canonicalize/1` gives an unknown
  # block type.
  def tool_use_block(call), do: %{"type" => "tool_use", "unrecognized" => call}

  @doc """
  Projects a tool-definition list. `nil` in, `nil` out: a dialect's
  `parse_request/1` distinguishes "no tools" from "an empty tool list", and
  so does the capability gate reading it.
  """
  @spec tools(tools :: term()) :: [map()] | nil
  def tools(tools) when is_list(tools), do: Enum.map(tools, &tool/1)
  def tools(_tools), do: nil

  @doc """
  Projects one tool definition onto `name` + `input_schema`.

  Chat Completions wraps the definition in a `function` object; Responses
  lays it flat and calls the schema `parameters`. Both become Anthropic's
  spelling, and unknown fields — `strict` among them — ride through
  untouched. A definition already stating `input_schema` is left alone, so a
  malformed body carrying both spellings keeps the documented one.

  Only function tools project. A hosted tool (`web_search`,
  `code_interpreter`) has no cross-provider equivalent and no schema to
  rename, so it stays exactly as sent — advertised, and counted as a
  translation loss rather than forwarded as a husk (ADR-0112 decision 3).
  """
  @spec tool(tool :: term()) :: term()
  def tool(%{"function" => %{"name" => name} = function}) when is_binary(name) do
    function
    |> Map.delete("type")
    |> rename_schema()
  end

  def tool(%{"parameters" => schema} = tool)
      when is_map(schema) and not is_map_key(tool, "input_schema") do
    tool |> Map.delete("type") |> rename_schema()
  end

  def tool(tool), do: tool

  @doc """
  Decodes a wire `arguments` string into the object `tool_use.input` is.

  A fragment that never formed valid JSON is kept as the string it was rather
  than dropped — the observation plane would otherwise record a tool call
  with no input at all, which is indistinguishable from a call that took
  none.
  """
  @spec decode_arguments(arguments :: term()) :: term()
  def decode_arguments(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, %{} = decoded} -> decoded
      _not_json -> arguments
    end
  end

  def decode_arguments(arguments), do: arguments

  defp rename_schema(%{"parameters" => schema} = tool) when is_map(schema),
    do: tool |> Map.delete("parameters") |> Map.put("input_schema", schema)

  defp rename_schema(tool), do: Map.delete(tool, "parameters")

  # An assistant turn that carried text *and* called a tool keeps both, text
  # first, which is the order Anthropic sends. An empty string is not a text
  # block: it is what the OpenAI wire says instead of `null`, and hashing it
  # as one would make every Chat assistant turn the same 27-character
  # content block.
  defp text_blocks(nil), do: []
  defp text_blocks(""), do: []
  defp text_blocks(content) when is_binary(content), do: [%{"type" => "text", "text" => content}]
  defp text_blocks(content) when is_list(content), do: content
  defp text_blocks(content), do: [content]

  defp tools_in_place(tools) when is_list(tools), do: Enum.map(tools, &tool/1)
  defp tools_in_place(tools), do: tools

  defp update_present(body, key, fun) do
    case body do
      %{^key => value} -> Map.put(body, key, fun.(value))
      _absent -> body
    end
  end

  defp drop_nils(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
