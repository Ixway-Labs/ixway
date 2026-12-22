defmodule Ixway.Dialect.Gemini do
  @moduledoc """
  The Gemini API (`generateContent`) ingress dialect, which Gemini CLI and
  the Google GenAI SDKs speak (ADR-0294, docs/design/gemini-native-ingress.md).

  Three things set it apart from the other dialects:

    * **The model and the stream flag live in the path**
      (`/v1beta/models/{model}:streamGenerateContent`), not the body.
      `route/3` reads them, and `project/2` states them on the parsed copy so
      the gateway's planners read them where they read every other dialect's.
    * **One projection, `block_sections/1`,** turns `contents`,
      `systemInstruction` and `functionDeclarations` into the Anthropic-shaped
      canonical vocabulary (ADR-0075, ADR-0113). Routing facts, budgets, the
      block walk, classification, accretion and translation all read it, so
      a Gemini CLI turn threads on the same terms as a Claude Code one. The
      client's bytes are still what a Gemini-wire backend receives.
    * **A stream has no terminal sentinel.** The last chunk carries a
      candidate `finishReason` (or `promptFeedback.blockReason`) and the
      final `usageMetadata`, which repeats running totals. Streams arrive as
      SSE (`alt=sse`, what the SDKs ask for) or as one JSON array.

  Usage (`normalize_usage/1`): `promptTokenCount` already includes
  `cachedContentTokenCount` (`input_includes_cached: true`), tool-use prompt
  tokens are input, and thoughts bill as output. Absent counts stay nil.
  """

  @behaviour Ixway.Dialect

  alias Ixway.Chat
  alias Ixway.Dialect.{Anthropic, SSE}

  @type route :: %{
          required(:model) => String.t(),
          required(:method) => :generate | :stream | :count_tokens,
          required(:version) => String.t(),
          required(:sse) => boolean(),
          # Added by the gateway once the body is parsed.
          optional(:cached_content) => boolean(),
          optional(:include_thoughts) => boolean()
        }

  @methods %{
    "generateContent" => :generate,
    "streamGenerateContent" => :stream,
    "countTokens" => :count_tokens
  }
  @wire_methods Map.new(@methods, fn {wire, method} -> {method, wire} end)

  # `/v1beta/models/{model}:{method}`, or the bare `/models/...` a `/v1` base
  # normalizes to. `{model}` may be URL-encoded and may carry no `/`: tuned
  # models (`tunedModels/...`) are not served.
  @generate_path ~r{\A/(?:(v1beta)/)?models/([^/]+?):(generateContent|streamGenerateContent|countTokens)\z}
  @listing_path ~r{\A/v1beta/models(?:/([^/:]+))?/?\z}

  @default_root "https://generativelanguage.googleapis.com"

  ## Routes

  @doc """
  Recognises a Gemini route. `normalized` is `IxwayWeb.MachineApi.normalize_path/1`
  of the raw path, whose `/v1` the normalization removed; `raw` says which
  API version the client addressed. Returns `{kind, route}` or nil.
  """
  @spec route(
          method :: String.t(),
          normalized :: String.t(),
          raw :: String.t(),
          query :: String.t()
        ) ::
          {:chat | :count_tokens, route()} | {:models, String.t() | nil} | nil
  def route("POST", normalized, raw, query) do
    with true <- String.contains?(normalized, "models/"),
         [_all, beta, model, wire] <- Regex.run(@generate_path, URI.decode(normalized)),
         true <- valid_model?(model) do
      method = Map.fetch!(@methods, wire)

      route = %{
        model: model,
        method: method,
        version: version(beta, raw),
        sse: method == :stream and sse_query?(query)
      }

      {if(method == :count_tokens, do: :count_tokens, else: :chat), route}
    else
      _ -> nil
    end
  end

  def route("GET", normalized, _raw, _query) do
    case Regex.run(@listing_path, normalized) do
      [_all] -> {:models, nil}
      [_all, model] -> {:models, URI.decode(model)}
      nil -> nil
    end
  end

  def route(_method, _normalized, _raw, _query), do: nil

  defp valid_model?(model), do: model != "" and not String.contains?(model, ["/", "?", "#"])

  defp version("v1beta", _raw), do: "v1beta"
  defp version(_none, raw), do: if(String.match?(raw, ~r{\A/+v1/}i), do: "v1", else: "v1beta")

  defp sse_query?(query) when is_binary(query) do
    query |> URI.query_decoder() |> Enum.any?(&(&1 == {"alt", "sse"}))
  rescue
    _malformed -> false
  end

  defp sse_query?(_query), do: false

  @doc """
  The query relayed upstream: the client's, less `key`. A Gemini client may
  send its key as `?key=`, and that key is an Ixway key, which must never
  reach a provider (it is redacted from captures by the same rule).
  """
  @spec forwardable_query(query :: String.t()) :: String.t()
  def forwardable_query(""), do: ""

  # Every pair is decoded: `k%65y=` names the same parameter `query_key/1`
  # authenticates, so a substring check would forward it.
  def forwardable_query(query) when is_binary(query) do
    query
    |> String.split("&")
    |> Enum.reject(&query_key?(&1, "key"))
    |> Enum.join("&")
  end

  # A pair whose name will not decode is dropped too: `query_key/1` cannot
  # have read a key from it, and a malformed credential is still one.
  defp query_key?(pair, name) do
    [key | _] = String.split(pair, "=", parts: 2)
    URI.decode_www_form(key) == name
  rescue
    _malformed -> true
  end

  @doc "The `key` query parameter, when the client sent one."
  @spec query_key(query :: String.t()) :: String.t() | nil
  def query_key(query) when is_binary(query) and query != "" do
    query
    |> URI.query_decoder()
    |> Enum.find_value(fn
      {"key", value} when value != "" -> value
      _ -> nil
    end)
  rescue
    _malformed -> nil
  end

  def query_key(_query), do: nil

  ## Ixway.Dialect

  # The model is in the path, so the generic one-argument form cannot name
  # an operation. The gateway asks `upstream_path/2` with the route.
  @impl true
  def upstream_path(_kind), do: "/v1beta/models"

  @doc "The upstream path for one routed request, against `target_model`."
  @spec upstream_path(route(), target_model :: String.t()) :: String.t()
  def upstream_path(%{version: version, method: method}, target_model) do
    "/" <> version <> "/models/" <> target_model <> ":" <> Map.fetch!(@wire_methods, method)
  end

  @doc """
  The origin a Gemini-wire backend's operations sit under: its `base_url`
  with a trailing `/v1beta` or `/v1` removed (ReqLLM's Google base carries
  the version), or Google's own.
  """
  @spec api_root(base_url :: String.t() | nil) :: String.t()
  def api_root(nil), do: @default_root

  def api_root(base_url) when is_binary(base_url) do
    base_url
    |> String.trim_trailing("/")
    |> String.replace(~r{/(v1beta|v1)\z}, "")
  end

  @impl true
  def parse_request(%{"contents" => _} = body), do: body |> project(nil) |> parse_request()

  def parse_request(%{} = projected) do
    with {:ok, %Chat.Request{} = chat} <- Anthropic.parse_request(projected) do
      {:ok, %{chat | ext: %{}}}
    end
  end

  @statuses %{
    invalid_request_error: {400, "INVALID_ARGUMENT"},
    request_too_large: {413, "INVALID_ARGUMENT"},
    authentication_error: {401, "UNAUTHENTICATED"},
    permission_error: {403, "PERMISSION_DENIED"},
    not_found_error: {404, "NOT_FOUND"},
    # ADR-0083's refusal keeps the 404 every dialect gives it.
    unknown_model: {404, "NOT_FOUND"},
    rate_limit_error: {429, "RESOURCE_EXHAUSTED"},
    api_error: {500, "INTERNAL"},
    overloaded_error: {503, "UNAVAILABLE"}
  }

  @doc "The canonical Google status for an HTTP status, as Google's own errors spell it."
  @spec google_status(http_status :: pos_integer()) :: String.t()
  def google_status(400), do: "INVALID_ARGUMENT"
  def google_status(401), do: "UNAUTHENTICATED"
  def google_status(403), do: "PERMISSION_DENIED"
  def google_status(404), do: "NOT_FOUND"
  def google_status(409), do: "ABORTED"
  def google_status(413), do: "INVALID_ARGUMENT"
  def google_status(429), do: "RESOURCE_EXHAUSTED"
  def google_status(499), do: "CANCELLED"
  def google_status(status) when status in [502, 503, 529], do: "UNAVAILABLE"
  def google_status(504), do: "DEADLINE_EXCEEDED"
  def google_status(status) when status in 400..499, do: "FAILED_PRECONDITION"
  def google_status(_status), do: "INTERNAL"

  @doc "Google's error envelope for an HTTP status and message."
  @spec error_envelope(http_status :: pos_integer(), message :: String.t()) :: map()
  def error_envelope(status, message) do
    %{"error" => %{"code" => status, "message" => message, "status" => google_status(status)}}
  end

  # Google's envelope, as the API itself returns it (a recorded 400 and 403
  # are in test/fixtures/gemini). The SDKs read `error.message` and
  # `error.code`.
  @impl true
  def error_body(kind, message, _request_id) do
    {status, google} = Map.fetch!(@statuses, kind)
    {status, %{"error" => %{"code" => status, "message" => message, "status" => google}}}
  end

  @impl true
  def extract_usage(stream?, http_status, body)

  def extract_usage(_stream, status, _body) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage(_stream, _status, body) when body in [nil, ""], do: {nil, nil}

  def extract_usage(_stream, status, body) when is_binary(body) do
    case framing(body) do
      :json -> body |> decode_chunks() |> usage_from_chunks()
      :array -> body |> decode_chunks() |> usage_from_chunks()
      :sse -> extract_usage_from_events(status, SSE.parse_json(body))
    end
  end

  @impl true
  def extract_usage_from_events(status, _events) when is_integer(status) and status >= 400,
    do: {nil, nil}

  def extract_usage_from_events(_status, events) when is_list(events) do
    events |> Enum.map(& &1.json) |> usage_from_chunks()
  end

  @doc """
  The response chunks in a captured body, whatever its framing: one JSON
  object (buffered), a JSON array (a stream without `alt=sse`), or SSE.
  Unparseable chunks are skipped.
  """
  @spec chunks(body :: binary() | nil) :: [map()]
  def chunks(body) when body in [nil, ""], do: []

  def chunks(body) when is_binary(body) do
    case framing(body) do
      :sse -> body |> SSE.parse_json() |> Enum.map(& &1.json) |> Enum.filter(&is_map/1)
      _json -> decode_chunks(body)
    end
  end

  @doc "How a captured body is framed."
  @spec framing(body :: binary()) :: :json | :array | :sse
  def framing(body) do
    case String.trim_leading(body) do
      "[" <> _ -> :array
      "{" <> _ -> :json
      _sse -> :sse
    end
  end

  defp decode_chunks(body) do
    case Jason.decode(body) do
      {:ok, list} when is_list(list) -> Enum.filter(list, &is_map/1)
      {:ok, %{} = map} -> [map]
      _ -> []
    end
  end

  # Every chunk repeats the running totals, so the last one wins.
  defp usage_from_chunks(chunks) do
    chunks
    |> Enum.filter(&is_map/1)
    |> Enum.reverse()
    |> Enum.find_value({nil, nil}, fn
      %{"usageMetadata" => %{} = usage} -> {normalize_usage(usage), usage}
      _ -> nil
    end)
  end

  @doc """
  Normalizes a `usageMetadata` object. `promptTokenCount` includes cached
  content; `toolUsePromptTokenCount` is billed as input; thoughts are billed
  as output, as OpenAI's reasoning tokens are. A response that reported no
  prompt count prices nothing (`input_tokens` nil), never zero.
  """
  @spec normalize_usage(usage :: map()) :: Ixway.Pricing.usage()
  def normalize_usage(usage) do
    prompt = count(usage["promptTokenCount"])
    tool_prompt = count(usage["toolUsePromptTokenCount"])
    candidates = count(usage["candidatesTokenCount"])
    thoughts = count(usage["thoughtsTokenCount"])

    output =
      cond do
        is_integer(candidates) -> candidates + (thoughts || 0)
        is_integer(thoughts) -> thoughts
        # A prompt-only chunk (a blocked prompt) generated nothing.
        is_integer(prompt) and is_integer(usage["totalTokenCount"]) -> 0
        true -> nil
      end

    %{
      "input_tokens" => if(is_integer(prompt), do: prompt + (tool_prompt || 0)),
      "output_tokens" => output,
      "cache_read_tokens" => count(usage["cachedContentTokenCount"]),
      "cache_write_tokens" => nil,
      "cache_write_5m_tokens" => nil,
      "cache_write_1h_tokens" => nil,
      "reasoning_tokens" => thoughts,
      "input_includes_cached" => true
    }
  end

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_value), do: nil

  ## Stream ends (ADR-0173)

  @doc """
  Whether a streamed body reached its end: a candidate with a
  `finishReason`, a blocked prompt, or the closing `]` of an array stream.
  """
  @spec terminated?(body :: binary()) :: boolean()
  def terminated?(body) when is_binary(body) do
    case framing(body) do
      :array ->
        String.ends_with?(String.trim_trailing(body), "]")

      :json ->
        true

      :sse ->
        SSE.any_complete?(
          SSE.event_tail(body, 4096),
          ["finishReason", "blockReason"],
          &final_event?/1
        )
    end
  end

  defp final_event?(event) do
    case Jason.decode(event.data) do
      {:ok, %{} = chunk} -> final_chunk?(chunk)
      _ -> false
    end
  end

  @doc "Whether a streamed body carries an in-band error chunk."
  @spec error_event?(body :: binary()) :: boolean()
  def error_event?(body) when is_binary(body) do
    SSE.any_complete?(SSE.event_tail(body, 4096), [~s("error")], fn event ->
      match?({:ok, %{"error" => _}}, Jason.decode(event.data))
    end)
  end

  defp final_chunk?(%{"promptFeedback" => %{"blockReason" => reason}}) when is_binary(reason),
    do: true

  defp final_chunk?(%{"candidates" => candidates}) when is_list(candidates),
    do: Enum.any?(candidates, &(is_map(&1) and is_binary(&1["finishReason"])))

  defp final_chunk?(_chunk), do: false

  @doc "An in-band SSE error frame around an error body."
  @spec error_frame(body :: map()) :: binary()
  def error_frame(body), do: "data: " <> Jason.encode!(body) <> "\r\n\r\n"

  ## The projection

  @doc """
  The parsed body the gateway plans with: `block_sections/1`, plus the
  route's model and stream flag and `generationConfig` in Anthropic's names.
  `route` nil (a stored body) leaves `model` and `stream` out.
  """
  @spec project(body :: map(), route :: route() | nil) :: map()
  def project(%{} = body, route) do
    config = map(body["generationConfig"] || body["generation_config"])

    body
    |> block_sections()
    |> put_present(
      "max_tokens",
      integer(config["maxOutputTokens"] || config["max_output_tokens"])
    )
    |> put_present("temperature", number(config["temperature"]))
    |> put_present("top_p", number(config["topP"] || config["top_p"]))
    |> put_present("top_k", integer(config["topK"] || config["top_k"]))
    |> put_present("stop_sequences", string_list(config["stopSequences"]))
    |> put_present(
      "thinking",
      thinking(map(config["thinkingConfig"] || config["thinking_config"]))
    )
    |> put_present("tool_choice", tool_choice(body["toolConfig"] || body["tool_config"]))
    |> put_present("include_thoughts", if(include_thoughts?(body), do: true))
    |> put_route(route)
  end

  defp put_route(projected, nil), do: projected

  defp put_route(projected, %{model: model, method: method}) do
    projected
    |> Map.put("model", model)
    |> Map.put("stream", method == :stream)
  end

  @doc """
  Projects a Gemini request body onto the canonical sections the block
  walker reads: `tools`, `system` and `messages`, Anthropic-shaped.

  `model` turns are `assistant`; `functionCall` and `functionResponse` are
  `tool_use` and `tool_result`, paired by id or, when Gemini sent none, by
  the latest unanswered call of that name. An id the client did not send is
  derived from the call's content, so the same call hashes the same in the
  response that made it and in the history that replays it. Thought
  signatures are opaque replay tokens, not content, and are not projected.
  """
  @spec block_sections(body :: map()) :: %{String.t() => list()}
  def block_sections(%{} = body) do
    system =
      (body["systemInstruction"] || body["system_instruction"])
      |> content_parts()
      |> Enum.flat_map(&part_blocks/1)
      |> Enum.filter(&(&1["type"] == "text"))

    {messages, _pending} =
      body
      |> Map.get("contents")
      |> List.wrap()
      |> Enum.map_reduce(%{}, &project_content/2)

    %{
      "tools" => tools(body["tools"]),
      "system" => system,
      "messages" => Enum.reject(messages, &is_nil/1)
    }
  end

  @doc """
  The canonical blocks for one candidate's response parts: what the client
  will replay as the next request's `model` turn, projected the same way.
  Consecutive text fragments of a stream are joined first, as the SDKs join
  them.
  """
  @spec response_blocks(parts :: [map()]) :: [map()]
  def response_blocks(parts) when is_list(parts) do
    {blocks, _pending} =
      parts
      |> coalesce_text()
      |> Enum.flat_map_reduce(%{}, &project_part/2)

    blocks
  end

  defp coalesce_text(parts) do
    parts
    |> Enum.filter(&is_map/1)
    |> Enum.chunk_while(
      nil,
      fn part, acc ->
        cond do
          plain_text?(part) and plain_text?(acc) ->
            {:cont, Map.update!(acc, "text", &(&1 <> part["text"]))}

          thought_text?(part) and thought_text?(acc) ->
            {:cont, Map.update!(acc, "text", &(&1 <> part["text"]))}

          is_nil(acc) ->
            {:cont, part}

          true ->
            {:cont, acc, part}
        end
      end,
      fn
        nil -> {:cont, nil}
        acc -> {:cont, acc, nil}
      end
    )
  end

  defp plain_text?(%{"text" => text} = part) when is_binary(text), do: part["thought"] != true
  defp plain_text?(_part), do: false

  defp thought_text?(%{"text" => text, "thought" => true}) when is_binary(text), do: true
  defp thought_text?(_part), do: false

  defp project_content(%{} = content, pending) do
    role = if content["role"] == "model", do: "assistant", else: "user"

    {blocks, pending} =
      content
      |> content_parts()
      |> Enum.flat_map_reduce(pending, &project_part/2)

    {%{"role" => role, "content" => blocks}, pending}
  end

  defp project_content(_content, pending), do: {nil, pending}

  defp content_parts(%{"parts" => parts}) when is_list(parts), do: parts
  defp content_parts(text) when is_binary(text), do: [%{"text" => text}]
  defp content_parts(_content), do: []

  # `pending` maps a function name to the ids of its calls not yet answered,
  # newest first, so an id-less `functionResponse` pairs with its call.
  defp project_part(%{"functionCall" => %{} = call}, pending) do
    name = string(call["name"]) || ""
    input = map(call["args"])
    id = string(call["id"]) || derived_call_id(name, input)
    block = %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
    {[block], Map.update(pending, name, [id], &[id | &1])}
  end

  defp project_part(%{"functionResponse" => %{} = response}, pending) do
    name = string(response["name"]) || ""
    {id, pending} = answer(pending, name, string(response["id"]))
    payload = map(response["response"])

    block =
      %{"type" => "tool_result", "tool_use_id" => id, "content" => result_text(payload)}
      |> put_present("is_error", if(error_only?(payload), do: true))

    {[block], pending}
  end

  defp project_part(part, pending), do: {part_blocks(part), pending}

  defp answer(pending, name, id) when is_binary(id) do
    {id, Map.update(pending, name, [], &List.delete(&1, id))}
  end

  defp answer(pending, name, nil) do
    case Map.get(pending, name, []) do
      [id | rest] -> {id, Map.put(pending, name, rest)}
      [] -> {derived_call_id(name, %{}), pending}
    end
  end

  defp part_blocks(%{"text" => text, "thought" => true}) when is_binary(text),
    do: [%{"type" => "thinking", "thinking" => text}]

  # Gemini closes a stream with an empty text part that carries only a
  # thought signature; it is no content, on either side of the replay.
  defp part_blocks(%{"text" => ""}), do: []

  defp part_blocks(%{"text" => text}) when is_binary(text),
    do: [%{"type" => "text", "text" => text}]

  defp part_blocks(%{"inlineData" => %{} = data}), do: [media(data, "base64", data["data"])]
  defp part_blocks(%{"inline_data" => %{} = data}), do: [media(data, "base64", data["data"])]
  defp part_blocks(%{"fileData" => %{} = data}), do: [media(data, "url", data["fileUri"])]
  defp part_blocks(%{"file_data" => %{} = data}), do: [media(data, "url", data["file_uri"])]

  defp part_blocks(%{"executableCode" => %{} = code}),
    do: [
      %{
        "type" => "text",
        "text" => "```#{String.downcase(code["language"] || "")}\n#{code["code"]}\n```"
      }
    ]

  defp part_blocks(%{"codeExecutionResult" => %{} = result}),
    do: [%{"type" => "text", "text" => to_string(result["output"] || "")}]

  # A part carrying only a thought signature, or a part type this build does
  # not know, keeps its own name rather than disappearing (Blocks' open list).
  defp part_blocks(%{} = part) do
    case part |> Map.drop(["thoughtSignature", "thought_signature", "thought"]) |> Map.keys() do
      [] -> []
      [kind | _] -> [%{"type" => "gemini_" <> kind}]
    end
  end

  defp part_blocks(_part), do: []

  defp media(data, source_type, payload) do
    mime = string(data["mimeType"] || data["mime_type"]) || "application/octet-stream"
    type = if String.starts_with?(mime, "image/"), do: "image", else: "document"
    source_key = if source_type == "url", do: "url", else: "data"

    %{
      "type" => type,
      "source" => %{"type" => source_type, "media_type" => mime, source_key => payload}
    }
  end

  defp derived_call_id(name, input) do
    digest =
      :crypto.hash(:sha256, [name, 0, Jason.encode!(input)])
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    "gemini_call_" <> digest
  end

  # Gemini CLI answers `{"output": "..."}` or `{"error": "..."}`; anything
  # else is carried as its JSON.
  defp result_text(%{"output" => output} = payload)
       when map_size(payload) == 1 and is_binary(output),
       do: output

  defp result_text(%{"error" => error} = payload)
       when map_size(payload) == 1 and is_binary(error),
       do: error

  defp result_text(payload), do: Jason.encode!(payload)

  defp error_only?(%{"error" => _} = payload), do: map_size(payload) == 1
  defp error_only?(_payload), do: false

  # Function declarations become tools. A built-in tool (`googleSearch`,
  # `codeExecution`, `urlContext`) has no name and no schema another
  # provider can run; it keeps its own type so translation counts it lost.
  defp tools(tools) when is_list(tools), do: Enum.flat_map(tools, &tool_entries/1)
  defp tools(_tools), do: []

  defp tool_entries(%{} = tool) do
    declarations =
      List.wrap(tool["functionDeclarations"] || tool["function_declarations"])

    functions =
      for %{"name" => name} = declaration <- declarations, is_binary(name) do
        %{"name" => name, "input_schema" => schema(declaration)}
        |> put_present("description", string(declaration["description"]))
      end

    builtins =
      for key <- Map.keys(tool), key not in ["functionDeclarations", "function_declarations"] do
        %{"type" => "gemini_builtin", "builtin" => key}
      end

    functions ++ builtins
  end

  defp tool_entries(_tool), do: []

  defp schema(declaration) do
    case declaration["parametersJsonSchema"] || declaration["parameters_json_schema"] do
      %{} = json_schema ->
        json_schema

      _ ->
        case declaration["parameters"] do
          %{} = openapi -> lower_types(openapi)
          _ -> %{"type" => "object", "properties" => %{}}
        end
    end
  end

  # The OpenAPI subset Gemini takes spells types in capitals (`OBJECT`,
  # `STRING`); JSON Schema, which every other provider reads, does not.
  defp lower_types(%{} = schema) do
    Map.new(schema, fn
      {"type", type} when is_binary(type) -> {"type", String.downcase(type)}
      {key, value} -> {key, lower_types(value)}
    end)
  end

  defp lower_types(list) when is_list(list), do: Enum.map(list, &lower_types/1)
  defp lower_types(value), do: value

  defp tool_choice(%{} = config) do
    calling = map(config["functionCallingConfig"] || config["function_calling_config"])
    allowed = string_list(calling["allowedFunctionNames"] || calling["allowed_function_names"])

    case {calling["mode"], allowed} do
      {"NONE", _} -> %{"type" => "none"}
      {"ANY", [name]} -> %{"type" => "tool", "name" => name}
      {"ANY", _} -> %{"type" => "any"}
      {"AUTO", _} -> %{"type" => "auto"}
      _ -> nil
    end
  end

  defp tool_choice(_config), do: nil

  # `thinkingBudget: 0` turns thinking off; a positive budget is Anthropic's
  # `budget_tokens`; `-1` (dynamic) and `thinkingLevel` state no budget, so
  # no default is overridden on their behalf.
  defp thinking(%{} = config) do
    case config["thinkingBudget"] || config["thinking_budget"] do
      0 ->
        %{"type" => "disabled"}

      budget when is_integer(budget) and budget > 0 ->
        %{"type" => "enabled", "budget_tokens" => budget}

      _ ->
        nil
    end
  end

  @doc "Whether the client asked to see thoughts (`thinkingConfig.includeThoughts`)."
  @spec include_thoughts?(body :: map() | nil) :: boolean()
  def include_thoughts?(%{} = body) do
    config = map(body["generationConfig"] || body["generation_config"])
    thinking = map(config["thinkingConfig"] || config["thinking_config"])
    (thinking["includeThoughts"] || thinking["include_thoughts"]) == true
  end

  def include_thoughts?(_body), do: false

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp map(%{} = value), do: value
  defp map(_value), do: %{}

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil

  defp number(value) when is_number(value), do: value
  defp number(_value), do: nil

  defp string_list(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp string_list(value) when is_binary(value), do: [value]
  defp string_list(_values), do: nil
end
