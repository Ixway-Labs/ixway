defmodule Ixway.Dialect.Responses do
  @moduledoc """
  OpenAI **Responses** dialect — the third ingress, and the only wire Codex
  CLI speaks. `WireApi::Responses` is Codex's sole variant since
  `wire_api = "chat"` was removed upstream, so a gateway without this path
  cannot front Codex at all.

  ## What Codex actually sends (captured from codex-cli 0.147.0)

  Not what the public Responses schema suggests. Codex sets
  `x-openai-internal-codex-responses-lite: true` and folds two things that
  the documented API keeps at the top level *into* `input`:

    * **Instructions** arrive as `developer`-role `message` items, not as a
      top-level `instructions` field. We hoist them to `system`, exactly as
      `Ixway.Dialect.OpenAIChat` hoists `system`/`developer` messages.
    * **Tools** arrive as a leading `{"type": "additional_tools"}` item whose
      `tools` is a list of *namespaces*, each holding the real definitions —
      two levels deep, not one. Flattening is not cosmetic: an unflattened
      body reads as tool-free, and `Ixway.Gateway.Capability.required/1`
      would route a tool-using Codex turn to a backend that cannot serve it.

  Plain SDK callers send neither shape, so both the documented form
  (top-level `instructions`, a bare string `input`) and Codex's form parse
  through the same clauses.

  ## MCP tools keep their server on the observation side only

  Codex puts an MCP server's tools in a namespace named after it
  (`mcp__github__`) and sends a call as a bare `name` beside a `namespace`
  field. The gateway cannot drop that field: upstream, and in the reply to
  the harness, the bare name plus its namespace is how Codex finds the tool.
  So `parse_request/1` — the struct egress translation reads — leaves names
  exactly as sent.

  `block_sections/1`, which only the observation plane reads, qualifies them
  instead (`qualify_mcp_name/2`): the spelling Codex itself logs and
  `Ixway.Execution.OTLPLogs` already joins. Only `mcp__` namespaces are
  touched. `functions`, `collaboration` and every other namespace stay
  byte-for-byte as sent, because their block hashes and spawn-tool detection
  (`spawn_agent`) are keyed on the bare name. Replay builds its blocks through
  `block_sections/1` as well, so a request's call and its replayed copy
  share one hash.

  `block_sections/1` also keeps `mcp_call` items — OpenAI's own remote MCP
  connector, one item that is both the call and its answer — as assistant
  blocks, verbatim, so history that echoes them back carries them. The
  translation path still skips them: a backend in another dialect has no
  such item to receive.

  `web_search_call` items — the hosted web search Codex runs on OpenAI's
  side, `action` `search` / `open_page` / `find_in_page` — are kept the same
  way, verbatim. Replay passes the output item through unchanged, so a
  search hashes the same in the response and in the history that echoes it.

  Keeping them changes the observed block sequence of a Codex session whose
  history carries one: each item is a new assistant message between
  messages whose own blocks and hashes are unchanged. Requests stored before
  this have no such blocks, so the first request of a live thread after the
  change is not a strict prefix extension of its parent; accretion falls
  back to its content-keyed walk against the same session's thread (the
  asserted session id keeps the session), adopts every existing message by
  identity and mints only the search messages. Sessions without a web
  search, and every non-Codex session, are untouched.

  ## Usage accounting

  Responses names its counts `input_tokens`/`output_tokens` (Chat Completions
  says `prompt`/`completion`), but the cached-input discriminator is the same as
  every other OpenAI surface: **`input_tokens` already includes the cached
  read**, so `input_includes_cached: true`. Absent detail objects stay `nil`;
  a fabricated zero would settle as a trusted $0.

  ## Session identity

  Codex carries an explicit, stable thread id (`thread-id` /
  `client_metadata.thread_id`, mirrored into `prompt_cache_key`), so its
  sessions do not need the content-first prefix reconstruction ADR-0007
  built for Claude Code. That is a stronger signal than anything the
  Anthropic ingress gets; the plug's session resolution prefers it.
  """

  @behaviour Ixway.Dialect

  alias Ixway.Chat
  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Responses.ToolOutcome
  alias Ixway.Dialect.SSE

  # Top-level fields this dialect consumes. Everything else rides in `ext`
  # verbatim (`store`, `include`, `prompt_cache_key`, `reasoning`, `text`,
  # `client_metadata`, `parallel_tool_calls`, …) so nothing Codex depends on
  # is dropped on a passthrough round trip.
  @known ~w(model input instructions max_output_tokens temperature top_p stream
            tool_choice tools metadata)

  @impl true
  def upstream_path(:chat), do: "/v1/responses"
  def upstream_path(:count_tokens), do: "/v1/responses"
  def upstream_path(:completions), do: "/v1/responses"

  @impl true
  def parse_request(%{"model" => model, "input" => []}) when is_binary(model),
    do: {:error, :invalid_request}

  def parse_request(%{"model" => model, "input" => nil}) when is_binary(model),
    do: {:error, :invalid_request}

  def parse_request(%{"model" => model, "input" => input} = body) when is_binary(model) do
    items = lift_input(input)

    {tools, system_parts, messages} = walk_items(items)

    system =
      [body["instructions"] | system_parts]
      |> Enum.reject(&(is_nil(&1) or &1 == ""))
      |> case do
        [] -> nil
        parts -> Enum.join(parts, "\n\n")
      end

    {:ok,
     %Chat.Request{
       model: model,
       max_tokens: body["max_output_tokens"],
       system: system,
       messages: messages,
       tools: normalize_tools(tools ++ List.wrap(body["tools"])),
       tool_choice: normalize_tool_choice(body["tool_choice"]),
       temperature: body["temperature"],
       top_p: body["top_p"],
       stop_sequences: [],
       metadata: body["metadata"],
       stream: body["stream"] == true,
       ext: Map.drop(body, @known)
     }}
  end

  def parse_request(_body), do: {:error, :invalid_request}

  # `input` is either a bare string (the SDK shorthand) or the item list.
  defp lift_input(input) when is_binary(input),
    do: [%{"type" => "message", "role" => "user", "content" => input}]

  defp lift_input(input) when is_list(input), do: input
  defp lift_input(_input), do: []

  # One pass over the item list, splitting it into the three normalized
  # sections. Order within `messages` is preserved; tools and system are
  # accumulated wherever they appear, since the documented API fixes neither
  # position.
  #
  # Each section accumulates reversed and is righted once at the end. An
  # appending fold would be quadratic in the item count, and the item count
  # here is the whole conversation — Codex re-sends every prior turn inside
  # `input` on every request, on the request path.
  defp walk_items(items) do
    {tools, system, messages} =
      Enum.reduce(items, {[], [], []}, fn item, {tools, system, messages} ->
        case classify(item) do
          {:tools, defs} -> {Enum.reverse(defs, tools), system, messages}
          {:system, text} -> {tools, [text | system], messages}
          {:message, message} -> {tools, system, [message | messages]}
          :skip -> {tools, system, messages}
        end
      end)

    {Enum.reverse(tools), Enum.reverse(system), Enum.reverse(messages)}
  end

  # Codex's tool carriage: `additional_tools.tools` is a list of namespaces,
  # each with its own `tools`. A namespace with no nested list is treated as
  # a definition itself, so a future flattening upstream still parses.
  defp classify(%{"type" => "additional_tools", "tools" => namespaces})
       when is_list(namespaces) do
    {:tools, Enum.flat_map(namespaces, &flatten_namespace/1)}
  end

  defp classify(%{"type" => "message", "role" => role} = item)
       when role in ["developer", "system"] do
    {:system, item |> Map.get("content") |> content_text()}
  end

  defp classify(%{"type" => "message", "role" => role} = item) when is_binary(role) do
    {:message, %{"role" => normalize_role(role), "content" => blocks(item["content"])}}
  end

  # A function call becomes the assistant turn that made it; its output
  # becomes the user turn carrying the result. That is the Anthropic block
  # vocabulary the normalized struct is defined in, and it is what
  # lets `Ixway.Observe.Blocks` hash a Codex tool round trip the same way it
  # hashes Claude Code's.
  defp classify(%{"type" => type} = item) when type in ["function_call", "custom_tool_call"] do
    {:message,
     %{
       "role" => "assistant",
       "content" => [
         %{
           "type" => "tool_use",
           "id" => item["call_id"] || item["id"],
           "name" => item["name"],
           "input" => call_input(item)
         }
       ]
     }}
  end

  defp classify(%{"type" => type} = item)
       when type in ["function_call_output", "custom_tool_call_output"] do
    {:message,
     %{
       "role" => "user",
       "content" => [
         %{
           "type" => "tool_result",
           "tool_use_id" => item["call_id"] || item["id"],
           "content" => item["output"]
         }
       ]
     }}
  end

  # Encrypted reasoning is round-tripped between turns (`include:
  # ["reasoning.encrypted_content"]`). It is opaque and must survive
  # verbatim, which is exactly what the raw-map block carriage is for.
  defp classify(%{"type" => "reasoning"} = item) do
    {:message, %{"role" => "assistant", "content" => [item]}}
  end

  # `type` is optional on an input message — the OpenAI documentation's own
  # examples omit it. Codex always sends one, which is how skipping these went
  # unnoticed: every other SDK client's history reached a translated backend
  # empty.
  defp classify(item),
    do: if(untyped_message?(item), do: classify(Map.put(item, "type", "message")), else: :skip)

  # Custom tools accept free-form programs. Even JSON-looking input is a
  # string, never function arguments. Both output and history use this path;
  # item id/status are transport metadata, while call_id joins the result.
  defp call_input(%{"type" => "custom_tool_call"} = item), do: item["input"]
  defp call_input(item), do: decode_arguments(item["arguments"])

  defp flatten_namespace(%{"tools" => tools}) when is_list(tools), do: tools
  defp flatten_namespace(%{} = tool), do: [tool]
  defp flatten_namespace(_other), do: []

  # Responses has no `system` role on the wire — `developer` is its name for
  # the same thing — and only `user`/`assistant` reach the messages list.
  defp normalize_role("assistant"), do: "assistant"
  defp normalize_role(_role), do: "user"

  # Content-part vocabulary: `input_text`/`output_text` are the same text a
  # block-shaped dialect calls `text`; `input_image` is its `image`.
  # Anything else rides through untouched rather than being guessed at.
  defp blocks(content) when is_binary(content), do: [%{"type" => "text", "text" => content}]

  defp blocks(content) when is_list(content), do: Enum.map(content, &block/1)
  defp blocks(nil), do: []
  defp blocks(content), do: [content]

  defp block(%{"type" => type, "text" => text}) when type in ["input_text", "output_text"],
    do: %{"type" => "text", "text" => text}

  defp block(%{"type" => "input_image"} = part),
    do: Map.put(part, "type", "image")

  defp block(part), do: part

  defp content_text(content) when is_binary(content), do: content

  defp content_text(content) when is_list(content) do
    Enum.map_join(content, fn
      %{"text" => text} when is_binary(text) -> text
      _part -> ""
    end)
  end

  defp content_text(_content), do: ""

  # Shared with the Chat dialect and its replayer: a call's `input` has to be
  # the same object whichever wire carried it, or two dialects' copies of one
  # tool call hash apart (ADR-0113).
  defp decode_arguments(arguments), do: Canonical.decode_arguments(arguments)

  # ADR-0112. `Chat.Request` is an Anthropic-shaped superset, so a Responses
  # tool is normalized *up*: it lays a function definition flat and names its
  # schema `parameters`, where every reader downstream expects `input_schema`.
  # The rewrite is `Ixway.Chat.Canonical.tool/1`, shared with the Chat dialect
  # and the observation plane's walk (ADR-0113) — one spelling, not one per
  # reader.
  #
  # A custom tool takes a free-form program rather than JSON arguments and has
  # no `parameters` at all, so it is left as it was: still advertised, still
  # without a schema. Projecting one means answering with `custom_tool_call`,
  # which is a separate seam.
  defp normalize_tools(tools), do: Enum.map(tools, &Canonical.tool/1)

  # Anthropic's vocabulary is the canonical one: its `any` is what Responses
  # spells `required`, and it names a specific tool with `type: "tool"`.
  # Anything else — `allowed_tools`, a hosted tool — resolves to nil and is
  # not forwarded, which leaves the backend on its own default rather than
  # sending it a directive from a dialect it does not speak.
  defp normalize_tool_choice("auto"), do: %{"type" => "auto"}
  defp normalize_tool_choice("required"), do: %{"type" => "any"}
  defp normalize_tool_choice("none"), do: %{"type" => "none"}

  defp normalize_tool_choice(%{"type" => "function", "name" => name}) when is_binary(name),
    do: %{"type" => "tool", "name" => name}

  defp normalize_tool_choice(_choice), do: nil

  @error_statuses %{
    invalid_request_error: 400,
    request_too_large: 413,
    authentication_error: 401,
    permission_error: 403,
    not_found_error: 404,
    # ADR-0083 — see the note in `Ixway.Dialect.Anthropic`.
    unknown_model: 404,
    rate_limit_error: 429,
    api_error: 500,
    overloaded_error: 503
  }

  @impl true
  def error_body(kind, message, _request_id) do
    status = Map.fetch!(@error_statuses, kind)

    {status,
     %{
       "error" => %{
         "message" => message,
         "type" => to_string(kind),
         "param" => nil,
         "code" => nil
       }
     }}
  end

  @impl true
  def extract_usage(stream?, http_status, body)

  def extract_usage(_stream, status, _body) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage(_stream, _status, nil), do: {nil, nil}
  def extract_usage(_stream, _status, ""), do: {nil, nil}

  def extract_usage(false, _status, body) do
    case Jason.decode(body) do
      {:ok, %{"usage" => usage}} when is_map(usage) -> {normalize_usage(usage), usage}
      _other -> {nil, nil}
    end
  end

  def extract_usage(_stream, status, body) do
    extract_usage_from_events(status, SSE.parse_json(body))
  end

  @impl true
  def extract_usage_from_events(http_status, events)

  def extract_usage_from_events(status, _events) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage_from_events(_status, events) do
    # Usage rides on the terminal frame's *response* object, not on the frame
    # itself: `response.completed` normally, `response.incomplete` when the
    # turn was cut short by a length or content stop. An interrupted stream
    # reaches neither, and yields nil rather than zeros.
    events
    |> Enum.reduce(nil, fn
      %{json: %{"response" => %{"usage" => usage}}}, _acc when is_map(usage) -> usage
      %{json: %{"usage" => usage}}, _acc when is_map(usage) -> usage
      _event, acc -> acc
    end)
    |> case do
      nil -> {nil, nil}
      usage -> {normalize_usage(usage), usage}
    end
  end

  @doc """
  True when an `input` item is a reference to an output item the provider
  stored, rather than content the client sent.

  OpenAI's schema requires only `id` on a reference: `type` may be omitted or
  null, and every other item that can carry an `id` requires its `type`. An
  untyped item with a `role` is never a reference, since clients replay a
  reply's `id` beside its `role` and `content`: it is a message
  (`untyped_message?/1`).
  """
  @spec item_reference?(item :: term()) :: boolean()
  def item_reference?(%{"type" => type}) when is_binary(type), do: type == "item_reference"

  def item_reference?(%{"id" => id} = item) when is_binary(id),
    do: is_nil(item["type"]) and is_nil(item["role"])

  def item_reference?(_item), do: false

  @typedoc "An id a request names in the provider's store, and the field that names it."
  @type stored_reference :: {:previous_response_id | :item, String.t()}

  # Items a client sends in full: replaying one with its id asks the provider
  # for nothing it stored.
  @self_contained ~w(function_call function_call_output custom_tool_call custom_tool_call_output)

  @doc """
  Every id in a request body that the provider would look up in its store.

  That is `previous_response_id`, each `item_reference` in either spelling
  (`item_reference?/1`), and each output item sent back by id without its
  content, such as reasoning without `encrypted_content` or a hosted tool
  call. Messages, function and custom tool calls with their outputs, and
  encrypted reasoning carry their content and are left out. `conversation`
  names another kind of object and is not included.
  """
  @spec stored_references(body :: map()) :: [stored_reference()]
  def stored_references(%{} = body) do
    items =
      case body["input"] do
        input when is_list(input) -> for item <- input, id = stored_item_id(item), do: {:item, id}
        _text_or_absent -> []
      end

    case body["previous_response_id"] do
      id when is_binary(id) -> [{:previous_response_id, id} | items]
      _absent -> items
    end
  end

  defp stored_item_id(%{"type" => "mcp_approval_response", "approval_request_id" => id})
       when is_binary(id),
       do: id

  defp stored_item_id(%{"id" => id} = item) when is_binary(id),
    do: if(self_contained?(item), do: nil, else: id)

  defp stored_item_id(_item), do: nil

  defp self_contained?(%{"type" => "message", "content" => content}), do: not is_nil(content)
  defp self_contained?(%{"type" => type}) when type in @self_contained, do: true

  defp self_contained?(%{"type" => "reasoning", "encrypted_content" => content}),
    do: is_binary(content) and content != ""

  defp self_contained?(%{"content" => content} = item),
    do: untyped_message?(item) and not is_nil(content)

  defp self_contained?(_item), do: false

  @doc """
  True when an `input` item is a message that doesn't say so: it has a `role`,
  and its `type` is omitted or null.

  Every reader of input items asks this, so that both spellings are the same
  message to translation, routing and the observation plane.
  """
  @spec untyped_message?(item :: term()) :: boolean()
  def untyped_message?(%{"role" => role} = item) when is_binary(role), do: is_nil(item["type"])
  def untyped_message?(_item), do: false

  @doc """
  Projects a Responses body into the `tools`/`system`/`messages` sections
  `Ixway.Observe.Blocks.walk/1` hashes.

  Deliberately *not* `parse_request/1` with the struct thrown away: that
  joins every developer message into one system string, and a single block
  covering 40KB of instructions breaks its hash whenever any part of it
  moves. Codex sends its instructions as four separate developer messages
  that change independently — the memory block, the collaboration block, the
  plugin list — so each stays its own block here, and a turn that only
  changes one of them keeps the rest of the prefix intact (ADR-0007).
  """
  @spec block_sections(map()) :: %{required(String.t()) => list()}
  def block_sections(%{"input" => input}) do
    items = input |> lift_input() |> Enum.map(&qualify_item/1)

    {tools, system, messages} =
      Enum.reduce(items, {[], [], []}, fn item, {tools, system, messages} ->
        case classify_observed(item) do
          {:tools, defs} ->
            {Enum.reverse(defs, tools), system, messages}

          {:system, _joined} ->
            {tools, item["content"] |> blocks() |> Enum.reverse(system), messages}

          {:message, message} ->
            {tools, system, [with_outcome(message, item) | messages]}

          :skip ->
            {tools, system, messages}
        end
      end)

    %{
      "tools" => Enum.reverse(tools),
      "system" => Enum.reverse(system),
      "messages" => Enum.reverse(messages)
    }
  end

  def block_sections(_body), do: %{"tools" => [], "system" => [], "messages" => []}

  # A provider-executed MCP call has no counterpart in the translated
  # vocabulary, so only the observation projection keeps it, as the raw item
  # (the same carriage as `reasoning`). Replay passes the output item through
  # unchanged, so both sides hash the same map.
  defp classify_observed(%{"type" => type} = item) when type in ["mcp_call", "web_search_call"],
    do: {:message, %{"role" => "assistant", "content" => [item]}}

  # A client that stores its responses can resend an earlier output item as
  # a reference to its id (the Vercel AI SDK's default for assistant text,
  # reasoning and provider-executed tool calls). The provider expands it;
  # only the id is on the wire. Observed as the item in an assistant
  # message, so the conversation keeps the turn it stands for: a later
  # request carries an earlier reply (classification), and the thread holds
  # its place. Its `type` is written out where the client left it off, so a
  # reference is one block whether its `type` was sent, omitted or null; any
  # other key it carries is kept and still tells two blocks apart. Translation
  # never sees it: a translated backend has no store to resolve it against.
  defp classify_observed(%{"id" => id} = item) when is_binary(id) do
    if item_reference?(item),
      do:
        {:message,
         %{"role" => "assistant", "content" => [Map.put(item, "type", "item_reference")]}},
      else: classify(item)
  end

  defp classify_observed(item), do: classify(item)

  @doc """
  The name an MCP tool is observed under: `namespace` joined to `name` the
  way Codex spells it (`mcp__github__create_issue`).

  A namespace already ending in `__` is concatenated directly, any other is
  joined with `__`. Callers pass only `mcp__` namespaces; see the moduledoc
  for why every other namespace stays bare.
  """
  @spec qualify_mcp_name(namespace :: String.t(), name :: String.t()) :: String.t()
  def qualify_mcp_name(namespace, name) do
    if String.ends_with?(namespace, "__"), do: namespace <> name, else: namespace <> "__" <> name
  end

  defp qualify_item(%{"type" => "additional_tools", "tools" => namespaces} = item)
       when is_list(namespaces),
       do: %{item | "tools" => Enum.map(namespaces, &qualify_namespace/1)}

  defp qualify_item(
         %{"type" => type, "namespace" => "mcp__" <> _ = namespace, "name" => name} = item
       )
       when type in ["function_call", "custom_tool_call"] and is_binary(name),
       do: %{item | "name" => qualify_mcp_name(namespace, name)}

  defp qualify_item(item), do: item

  defp qualify_namespace(%{"name" => "mcp__" <> _ = namespace, "tools" => tools} = ns)
       when is_list(tools),
       do: %{ns | "tools" => Enum.map(tools, &qualify_definition(&1, namespace))}

  defp qualify_namespace(ns), do: ns

  defp qualify_definition(%{"name" => name} = definition, namespace) when is_binary(name),
    do: %{definition | "name" => qualify_mcp_name(namespace, name)}

  defp qualify_definition(definition, _namespace), do: definition

  # The observation plane's reading of an output's error state, carried
  # beside the projected block rather than in it: an `is_error` key would
  # change every Codex result's hash and stored content, and this projection
  # is observation-only (`parse_request/1` never carries it upstream).
  defp with_outcome(
         %{"content" => [%{"type" => "tool_result"} = result]} = message,
         %{"type" => type} = item
       )
       when type in ["function_call_output", "custom_tool_call_output"] do
    outcome = ToolOutcome.error?(item["output"])
    %{message | "content" => [Map.put(result, ToolOutcome.key(), outcome)]}
  end

  defp with_outcome(message, _item), do: message

  @doc """
  Normalizes a Responses-shaped usage object.

  `input_tokens` includes the cached read (`input_includes_cached: true`),
  the same as Chat Completions and the opposite of Anthropic.

  The ChatGPT Codex backend sends
  `input_tokens_details.cache_write_tokens` — observed on a live `codex exec`
  through this gateway. OpenAI's cache lifetime is model-dependent, so this
  count stays in the provider-neutral write bucket rather than an Anthropic
  5-minute or 1-hour tier.
  A backend that omits the field still yields nil, never zero.
  """
  @spec normalize_usage(map()) :: Ixway.Pricing.usage()
  def normalize_usage(usage) do
    %{
      "input_tokens" => usage["input_tokens"],
      "output_tokens" => usage["output_tokens"],
      "cache_read_tokens" => get_in(usage, ["input_tokens_details", "cached_tokens"]),
      "cache_write_tokens" => get_in(usage, ["input_tokens_details", "cache_write_tokens"]),
      "cache_write_5m_tokens" => nil,
      "cache_write_1h_tokens" => nil,
      "reasoning_tokens" => get_in(usage, ["output_tokens_details", "reasoning_tokens"]),
      "input_includes_cached" => true
    }
  end
end
