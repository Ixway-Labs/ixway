defmodule Ixway.Observe.Redactor.Positions do
  @moduledoc """
  Where a captured body may keep a value, and what that value must look like.

  `Ixway.Observe.Redactor` masks by default. It walks a body from a known root
  and asks this module, at each object, what every field holds. A field that
  isn't listed for that object is masked with everything under it, so a
  protocol word such as `name`, `id` or `role` means nothing inside tool
  input, `user`, `metadata` or any field this table doesn't know.

  Being listed is not enough. `keep?/2` checks the value too:

    * `type`, `role`, stop reasons, statuses, media types and similar fields
      keep only words from the fixed lists here. A word a provider adds later
      is masked until it is added.
    * Measurements (`max_tokens`, `index`, everything numeric in `usage`) keep
      only numbers.
    * Provider ids keep only a known prefix followed by a long random part,
      and signatures only a long base64 run. Shorter or readable ones are
      masked, and equal ids still match because masking is deterministic.
    * Model and tool names keep only the characters providers accept, so a
      phrase with a space in it is masked. Anything they accept is kept:
      these are the names a reviewer still has to read.

  The table covers Anthropic Messages, OpenAI Chat Completions and OpenAI
  Responses. Other dialects are masked wherever they differ from those.
  """

  @typedoc """
  What a position holds: an object or leaf kind, a list of them, or an object
  whose field names are the author's (`{:named, spec}`).
  """
  @type spec :: atom() | {:each, spec()} | {:named, spec()}

  @block_types ~w(text thinking redacted_thinking image document search_result container_upload
                  tool_use tool_result tool_reference server_tool_use web_search_tool_result
                  web_search_result web_fetch_tool_result web_fetch_result
                  code_execution_tool_result code_execution_result mcp_tool_use mcp_tool_result
                  fallback compaction
                  input_text output_text summary_text reasoning_text refusal input_image input_file
                  input_audio image_url file reasoning function_call function_call_output
                  custom_tool_call custom_tool_call_output local_shell_call local_shell_call_output
                  web_search_call file_search_call code_interpreter_call image_generation_call
                  mcp_call mcp_list_tools item_reference additional_tools)

  # The blocks whose `name` is the called tool's.
  @call_types ~w(tool_use server_tool_use mcp_tool_use function_call custom_tool_call mcp_call)

  @event_types ~w(message message_start message_delta message_stop content_block_start
                  content_block_delta content_block_stop ping error
                  text_delta thinking_delta signature_delta input_json_delta citations_delta
                  compaction_delta
                  response.created response.in_progress response.completed response.failed
                  response.incomplete response.queued
                  response.output_item.added response.output_item.done
                  response.content_part.added response.content_part.done
                  response.output_text.delta response.output_text.done
                  response.output_text.annotation.added
                  response.refusal.delta response.refusal.done
                  response.reasoning_text.delta response.reasoning_text.done
                  response.reasoning_summary_part.added response.reasoning_summary_part.done
                  response.reasoning_summary_text.delta response.reasoning_summary_text.done
                  response.function_call_arguments.delta response.function_call_arguments.done
                  response.custom_tool_call_input.delta response.custom_tool_call_input.done
                  response.web_search_call.in_progress response.web_search_call.searching
                  response.web_search_call.completed)

  @option_types ~w(ephemeral base64 url content enabled disabled adaptive auto any none tool tools
                   function custom namespace allowed_tools direct json_schema json_object grammar
                   tokens input_tokens tool_uses thinking_turns
                   clear_thinking clear_tool_uses compact
                   bash text_editor computer code_execution web_search web_search_preview web_fetch
                   memory tool_search_tool_regex tool_search_tool_bm25 mcp mcp_toolset file_search
                   code_interpreter image_generation local_shell shell apply_patch)

  @schema_types ~w(object array string number integer boolean null)

  @errors ~w(invalid_request_error authentication_error permission_error not_found_error
             request_too_large rate_limit_error api_error overloaded_error billing_error
             timeout_error server_error insufficient_quota rate_limit_exceeded unknown_model
             model_not_found context_length_exceeded)

  @words %{
    type: @block_types ++ @event_types ++ @option_types ++ @schema_types ++ @errors,
    role: ~w(system developer user assistant tool function),
    stop: ~w(end_turn max_tokens stop_sequence tool_use pause_turn refusal compaction
             model_context_window_exceeded stop length tool_calls function_call content_filter),
    status: ~w(completed incomplete in_progress failed cancelled queued searching),
    object: ~w(chat.completion chat.completion.chunk text_completion response list embedding),
    media_type: ~w(image/png image/jpeg image/gif image/webp application/pdf text/plain),
    ttl: ~w(5m 1h),
    level: ~w(none minimal low medium high xhigh max auto concise detailed),
    display: ~w(summarized omitted updates),
    tier: ~w(auto default flex priority standard standard_only scale batch fast),
    tool_choice: ~w(auto none required any),
    quantity: ~w(all),
    schema_format: ~w(date-time date time duration email hostname ipv4 ipv6 uri uri-reference
                      uuid regex json-pointer int32 int64 float double byte binary),
    schema_uri: ~w(https://json-schema.org/draft/2020-12/schema
                   https://json-schema.org/draft/2019-09/schema
                   http://json-schema.org/draft-07/schema# http://json-schema.org/draft-07/schema)
  }

  @cache_control %{"type" => :type, "ttl" => :ttl}

  @block %{
    "type" => :type,
    "id" => :id,
    "tool_use_id" => :id,
    "tool_call_id" => :id,
    "call_id" => :id,
    "index" => :number,
    "role" => :role,
    "status" => :status,
    "signature" => :signature,
    "cache_control" => :cache_control,
    "source" => :source,
    "caller" => :caller,
    "content" => {:each, :block},
    "summary" => {:each, :block},
    "output" => {:each, :block},
    "tools" => {:each, :tool},
    "tool_calls" => {:each, :tool_call},
    "function_call" => :function
  }

  @request %{
    "model" => :model,
    "messages" => {:each, :block},
    "system" => {:each, :block},
    "input" => {:each, :block},
    "tools" => {:each, :tool},
    "functions" => {:each, :tool},
    "tool_choice" => :tool_choice,
    "max_tokens" => :number,
    "max_completion_tokens" => :number,
    "max_output_tokens" => :number,
    "temperature" => :number,
    "top_p" => :number,
    "top_k" => :number,
    "top_logprobs" => :number,
    "presence_penalty" => :number,
    "frequency_penalty" => :number,
    "n" => :number,
    "dimensions" => :number,
    "thinking" => :thinking,
    "reasoning" => :reasoning,
    "reasoning_effort" => :level,
    "context_management" => :context_management,
    "output_config" => :output_config,
    "response_format" => :format,
    "text" => :output_config,
    "cache_control" => :cache_control,
    "service_tier" => :tier,
    "speed" => :tier,
    "anthropic_version" => :version,
    "anthropic_beta" => {:each, :beta},
    "previous_response_id" => :id,
    "metadata" => :metadata
  }

  # A Responses object repeats the request's settings, so it extends them.
  @response Map.merge(@request, %{
              "type" => :type,
              "object" => :object,
              "id" => :id,
              "item_id" => :id,
              "role" => :role,
              "status" => :status,
              "stop_reason" => :stop,
              "usage" => {:each, :usage},
              "created" => :number,
              "created_at" => :number,
              "completed_at" => :number,
              "index" => :number,
              "output_index" => :number,
              "content_index" => :number,
              "summary_index" => :number,
              "sequence_number" => :number,
              "content" => {:each, :block},
              "content_block" => :block,
              "output" => {:each, :block},
              "item" => :block,
              "part" => :block,
              "delta" => :delta,
              "choices" => {:each, :choice},
              "data" => {:each, :response},
              "message" => :response,
              "response" => :response,
              "x_groq" => :response,
              "error" => :error
            })

  @schema %{
    "type" => {:each, :type},
    "format" => :schema_format,
    "$schema" => :schema_uri,
    "$ref" => :reference,
    "required" => {:each, :property},
    "enum" => {:each, :literal},
    "const" => :literal,
    "properties" => {:named, :schema},
    "patternProperties" => {:named, :schema},
    "dependentSchemas" => {:named, :schema},
    "$defs" => {:named, :schema},
    "definitions" => {:named, :schema},
    "items" => {:each, :schema},
    "prefixItems" => {:each, :schema},
    "allOf" => {:each, :schema},
    "anyOf" => {:each, :schema},
    "oneOf" => {:each, :schema},
    "not" => :schema,
    "if" => :schema,
    "then" => :schema,
    "else" => :schema,
    "contains" => :schema,
    "propertyNames" => :schema,
    "additionalProperties" => :schema,
    "minimum" => :number,
    "maximum" => :number,
    "exclusiveMinimum" => :number,
    "exclusiveMaximum" => :number,
    "multipleOf" => :number,
    "minLength" => :number,
    "maxLength" => :number,
    "minItems" => :number,
    "maxItems" => :number,
    "minProperties" => :number,
    "maxProperties" => :number
  }

  @fields %{
    request: @request,
    response: @response,
    block: @block,
    schema: @schema,
    cache_control: @cache_control,
    source: %{"type" => :type, "media_type" => :media_type},
    caller: %{"type" => :type, "tool_id" => :id},
    tool_call: %{
      "type" => :type,
      "id" => :id,
      "index" => :number,
      "function" => :function,
      "custom" => :function
    },
    function: %{"name" => :tool_name},
    tool: %{
      "type" => :type,
      "name" => :tool_name,
      "input_schema" => :schema,
      "parameters" => :schema,
      "function" => :tool,
      "tools" => {:each, :tool},
      "format" => :format,
      "cache_control" => :cache_control,
      "max_uses" => :number
    },
    tool_choice: %{
      "type" => :type,
      "name" => :tool_name,
      "function" => :function,
      "mode" => :tool_choice,
      "tools" => {:each, :tool_choice}
    },
    thinking: %{"type" => :type, "budget_tokens" => :number, "display" => :display},
    reasoning: %{"effort" => :level, "summary" => :level},
    context_management: %{"edits" => {:each, :edit}, "applied_edits" => {:each, :edit}},
    edit: %{
      "type" => :type,
      "keep" => :quantity,
      "trigger" => :quantity,
      "clear_at_least" => :quantity,
      "exclude_tools" => {:each, :tool_name},
      "cleared_input_tokens" => :number,
      "cleared_tool_uses" => :number,
      "cleared_thinking_turns" => :number
    },
    quantity: %{"type" => :type, "value" => :number},
    output_config: %{"effort" => :level, "verbosity" => :level, "format" => :format},
    format: %{"type" => :type, "schema" => :schema, "json_schema" => :format},
    delta: %{
      "type" => :type,
      "role" => :role,
      "stop_reason" => :stop,
      "signature" => :signature,
      "estimated_tokens" => :number,
      "tool_calls" => {:each, :tool_call},
      "function_call" => :function
    },
    choice: %{
      "index" => :number,
      "finish_reason" => :stop,
      "message" => :block,
      "delta" => :delta
    },
    error: %{"type" => :type, "code" => :type},
    usage: %{"service_tier" => :tier, "speed" => :tier, "type" => :type}
  }

  @request_marks ~w(messages system input tools prompt)

  @doc "The kind of document a decoded body or event is, judged by its fields."
  @spec root(value :: term()) :: spec()
  def root(%{"type" => type}) when type in @block_types, do: :block
  def root(%{"type" => _type}), do: :response
  def root(%{"object" => _object}), do: :response

  def root(map) when is_map(map),
    do: if(Enum.any?(@request_marks, &is_map_key(map, &1)), do: :request, else: :response)

  def root(_other), do: :mask

  @doc """
  What `field` of `object` holds, when `object` sits at `spec`. `:mask` for a
  field that isn't recognised there.
  """
  @spec field(spec :: spec(), object :: map(), field :: String.t()) :: spec()
  def field(:block, %{"type" => type}, "name") when type in @call_types, do: :tool_name
  def field(:block, %{"type" => "tool_reference"}, "tool_name"), do: :tool_name
  def field(:block, %{"role" => "function"}, "name"), do: :tool_name

  # Usage is measurement all the way down, and providers add counters freely.
  def field(:usage, _object, field), do: Map.get(@fields.usage, field, {:each, :usage})

  def field(spec, _object, field) do
    case @fields do
      %{^spec => %{^field => inner}} -> inner
      _unlisted -> :mask
    end
  end

  @doc "Whether a string or number may stay as it is at `spec`."
  @spec keep?(spec :: spec(), value :: String.t() | number()) :: boolean()
  def keep?(spec, number) when is_number(number), do: spec in [:number, :usage, :literal]
  def keep?(:type, type), do: type in @words.type or undated(type) in @option_types

  def keep?(:id, id),
    do:
      id =~
        ~r/\A(?:msg|toolu|srvtoolu|mcptoolu|call|chatcmpl|cmpl|resp|rs|fc|fco|ctc|ctco|ws|mcp)[_-](?=[A-Za-z]*[0-9])[A-Za-z0-9]{16,}\z/

  def keep?(:signature, signature), do: signature =~ ~r/\A[A-Za-z0-9+\/_-]{64,}={0,2}\z/

  def keep?(:model, model),
    do: model =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*(?::[A-Za-z0-9._-]+|@[0-9]{8})?(?:\[1m\])?\z/

  def keep?(:tool_name, name), do: name =~ ~r/\A[A-Za-z0-9_-]{1,128}\z/

  def keep?(:version, version),
    do: version =~ ~r/\A(?:vertex-|bedrock-)?[0-9]{4}-[0-9]{2}-[0-9]{2}\z/

  def keep?(:beta, beta), do: beta =~ ~r/\A[a-z0-9-]+-[0-9]{4}-[0-9]{2}-[0-9]{2}\z/
  def keep?(:reference, reference), do: reference =~ ~r/\A#[^\s]*\z/
  def keep?(spec, _authored) when spec in [:property, :literal], do: true
  def keep?(spec, word), do: word in Map.get(@words, spec, [])

  @doc "Whether an SSE `event:` name is one the protocols define."
  @spec event?(name :: String.t()) :: boolean()
  def event?(name), do: name in @event_types

  # Anthropic versions its tools and context edits by date: `bash_20250124`.
  defp undated(type) do
    case Regex.run(~r/\A(.+)_[0-9]{8}\z/, type) do
      [_type, name] -> name
      nil -> type
    end
  end
end
