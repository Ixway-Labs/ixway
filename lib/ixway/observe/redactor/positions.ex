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
    * Ids keep only the prefix that says who minted them (`id_prefix/1`).
      Signatures aren't listed at all, so they are masked like text. Equal ids
      still match because masking is deterministic.
    * Error codes keep known words and integers of up to five digits.
    * A tool call's `arguments` keep nothing but their JSON (`:arguments`).
    * A tool's schema keeps its `enum` and `const` values, which are part of
      its interface. A structured-output schema doesn't.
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

  # The words below come from the types the providers publish for their Messages,
  # Chat Completions and Responses APIs.
  @block_types ~w(text thinking redacted_thinking image document search_result container_upload
                  tool_use tool_result tool_reference server_tool_use web_search_tool_result
                  web_search_result web_fetch_tool_result web_fetch_result
                  code_execution_tool_result code_execution_result code_execution_output
                  encrypted_code_execution_result
                  bash_code_execution_tool_result bash_code_execution_result
                  bash_code_execution_output
                  text_editor_code_execution_tool_result text_editor_code_execution_view_result
                  text_editor_code_execution_create_result
                  text_editor_code_execution_str_replace_result
                  tool_search_tool_result tool_search_tool_search_result
                  advisor_tool_result advisor_result advisor_redacted_result browser_state
                  mcp_tool_use mcp_tool_result mcp_tool_listing tool_addition tool_removal
                  incomplete_text incomplete_thinking incomplete_tool_use
                  incomplete_server_tool_use incomplete_mcp_tool_use
                  fallback compaction
                  input_text output_text summary_text reasoning_text refusal input_image input_file
                  input_audio image_url file reasoning function_call function_call_output
                  custom_tool_call custom_tool_call_output local_shell_call local_shell_call_output
                  shell_call shell_call_output apply_patch_call apply_patch_call_output
                  computer_call computer_call_output computer_screenshot
                  web_search_call file_search_call code_interpreter_call image_generation_call
                  tool_search_call tool_search_output program program_output
                  clock_call clock_call_output video_metadata_call video_metadata_call_output
                  video_read_call video_read_call_output
                  mcp_call mcp_list_tools mcp_approval_request mcp_approval_response
                  item_reference additional_tools compaction_trigger configuration_update
                  current_time_reminder)

  # The blocks whose `name` is the called tool's.
  @call_types ~w(tool_use server_tool_use mcp_tool_use function_call custom_tool_call mcp_call
                 mcp_approval_request incomplete_tool_use incomplete_server_tool_use
                 incomplete_mcp_tool_use)

  # The blocks and events whose `arguments` are a tool call's, as a JSON string.
  @argument_types ~w(function_call mcp_call mcp_approval_request
                     response.function_call_arguments.done response.mcp_call_arguments.done)

  # The events whose `delta` is a piece of such a string.
  @argument_deltas ~w(response.function_call_arguments.delta response.mcp_call_arguments.delta)

  @event_types ~w(message message_start message_delta message_stop content_block_start
                  content_block_delta content_block_stop ping error
                  text_delta thinking_delta signature_delta input_json_delta citations_delta
                  compaction_delta
                  response.create response.steer response.steer.accepted response.steer.pending
                  response.steer.failed
                  response.created response.in_progress response.completed response.failed
                  response.incomplete response.queued response.compaction.compacting
                  response.output_item.added response.output_item.done
                  response.content_part.added response.content_part.done
                  response.output_text.delta response.output_text.done
                  response.output_text.annotation.added
                  response.refusal.delta response.refusal.done
                  response.reasoning_text.delta response.reasoning_text.done
                  response.reasoning_summary_part.added response.reasoning_summary_part.done
                  response.reasoning_summary_text.delta response.reasoning_summary_text.done
                  response.audio.delta response.audio.done
                  response.audio.transcript.delta response.audio.transcript.done
                  response.function_call_arguments.delta response.function_call_arguments.done
                  response.custom_tool_call_input.delta response.custom_tool_call_input.done
                  response.web_search_call.in_progress response.web_search_call.searching
                  response.web_search_call.completed
                  response.file_search_call.in_progress response.file_search_call.searching
                  response.file_search_call.completed
                  response.code_interpreter_call.in_progress
                  response.code_interpreter_call.interpreting
                  response.code_interpreter_call.completed
                  response.code_interpreter_call_code.delta
                  response.code_interpreter_call_code.done
                  response.image_generation_call.in_progress
                  response.image_generation_call.generating
                  response.image_generation_call.partial_image
                  response.image_generation_call.completed
                  response.mcp_call.in_progress response.mcp_call.completed
                  response.mcp_call.failed
                  response.mcp_call_arguments.delta response.mcp_call_arguments.done
                  response.mcp_list_tools.in_progress response.mcp_list_tools.completed
                  response.mcp_list_tools.failed
                  response.shell_call_command.added response.shell_call_command.delta
                  response.shell_call_command.done
                  response.shell_call_output_content.delta response.shell_call_output_content.done)

  @option_types ~w(ephemeral base64 url content enabled disabled adaptive auto any none tool tools
                   function custom namespace allowed_tools direct json_schema json_object grammar
                   tokens input_tokens tool_uses thinking_turns
                   clear_thinking clear_tool_uses compact
                   bash text_editor computer code_execution web_search web_search_preview web_fetch
                   memory advisor tool_search tool_search_tool_regex tool_search_tool_bm25
                   mcp mcp_toolset computer_toolset browser_toolset agent_toolset
                   file_search code_interpreter image_generation computer_use computer_use_preview
                   local_shell shell apply_patch clock video_read programmatic_tool_calling
                   approximate allowlist container_auto container_reference local
                   anthropic skill_reference inline wait all only except
                   tool_definition mcp_tool_reference mcp_toolset_reference
                   reasoning_deadline input_video_reference content_part_buffer_reference)

  # What a hosted tool was asked to do, and the parts of what it answered.
  @action_types ~w(search open_page find_in_page find exec click double_click drag keypress move
                   screenshot scroll type wait create_file update_file delete_file
                   logs exit timeout image_result text_result)

  @citation_types ~w(char_location page_location content_block_location search_result_location
                     web_search_result_location
                     url_citation file_citation container_file_citation file_path)

  # Why a turn stopped, why a cache missed and which call a usage entry counts.
  @detail_types ~w(end_turn max_tokens stop_sequence tool_use pause_turn refusal compaction
                   model_context_window_exceeded server_timeout schema_enforcement_failed
                   model_changed system_changed tools_changed messages_changed
                   previous_message_not_found unavailable thinking_dropped
                   fallback_message advisor_message cache_hit cache_miss
                   comparison_response_not_found moderation_result moderation_results)

  @schema_types ~w(object array string number integer boolean null)

  @errors ~w(invalid_request_error authentication_error permission_error not_found_error
             request_too_large rate_limit_error api_error overloaded_error billing_error
             timeout_error server_error insufficient_quota rate_limit_exceeded unknown_model
             model_not_found context_length_exceeded
             web_search_tool_result_error web_fetch_tool_result_error
             code_execution_tool_result_error bash_code_execution_tool_result_error
             text_editor_code_execution_tool_result_error tool_search_tool_result_error
             advisor_tool_result_error
             mcp_protocol_error mcp_tool_execution_error http_error)

  @tool_errors ~w(unavailable max_uses_exceeded too_many_requests query_too_long
                  request_too_large invalid_tool_input execution_time_exceeded content_too_large
                  unsupported_content_type url_too_long url_not_allowed url_not_accessible
                  url_not_in_prior_context output_file_too_large file_not_found
                  string_not_found)

  @words %{
    type:
      @block_types ++
        @event_types ++
        @option_types ++
        @action_types ++ @citation_types ++ @detail_types ++ @schema_types ++ @errors,
    error_code: @errors ++ @tool_errors,
    role: ~w(system developer user assistant tool function),
    stop:
      ~w(end_turn max_tokens stop_sequence tool_use pause_turn refusal compaction
             model_context_window_exceeded server_timeout schema_enforcement_failed stop length tool_calls function_call content_filter),
    status: ~w(completed incomplete in_progress failed cancelled queued searching generating
               interpreting calling),
    object: ~w(chat.completion chat.completion.chunk text_completion response list embedding),
    media_type: ~w(image/png image/jpeg image/gif image/webp application/pdf text/plain),
    ttl: ~w(5m 1h),
    level: ~w(none minimal low medium high xhigh max auto concise detailed),
    display: ~w(summarized omitted updates),
    tier: ~w(auto default flex priority standard standard_only scale batch fast ultrafast),
    tool_choice: ~w(auto none required any),
    quantity: ~w(all),
    schema_format: ~w(date-time date time duration email hostname ipv4 ipv6 uri uri-reference
                      uuid regex json-pointer int32 int64 float double byte binary),
    schema_uri: ~w(https://json-schema.org/draft/2020-12/schema
                   https://json-schema.org/draft/2019-09/schema
                   http://json-schema.org/draft-07/schema# http://json-schema.org/draft-07/schema)
  }

  @cache_control %{"type" => :type, "ttl" => :ttl}

  # A closed list of the prefixes providers mint, with the marks Ixway and the
  # cloud platforms add after them. Nothing else in an id is kept.
  @id_prefixes for prefix <- ~w(msg toolu srvtoolu mcptoolu call resp rs fc fco ctc ctco ws mcp
                                chatcmpl cmpl),
                   mark <- ["_ixway_", "_bdrk_", "_vrtx_", "_", "-"],
                   do: prefix <> mark

  @block %{
    "type" => :type,
    "id" => :id,
    "tool_use_id" => :id,
    "tool_call_id" => :id,
    "call_id" => :id,
    "index" => :number,
    "role" => :role,
    "status" => :status,
    "approval_request_id" => :id,
    "container_id" => :id,
    "file_id" => :id,
    "error_code" => :error_code,
    "return_code" => :number,
    "cache_control" => :cache_control,
    "source" => :source,
    "citations" => {:each, :citation},
    "annotations" => {:each, :citation},
    "action" => :action,
    "actions" => {:each, :action},
    "operation" => :action,
    "outcome" => :typed,
    "environment" => :typed,
    "trigger" => :typed,
    "error" => :error,
    "caller" => :caller,
    "content" => {:each, :block},
    "summary" => {:each, :block},
    "output" => {:each, :result},
    "outputs" => {:each, :result},
    "results" => {:each, :result},
    "tool_references" => {:each, :result},
    "output_config" => :output_config,
    "tool" => :tool,
    "tools" => {:each, :tool},
    "tool_calls" => {:each, :tool_call},
    "function_call" => :function
  }

  # What a tool answered. It can hold blocks, but no calls: an object that looks
  # like one is the tool's own data, and so are its arguments.
  @result @block
          |> Map.drop(["tool_calls", "function_call"])
          |> Map.merge(%{"content" => {:each, :result}, "summary" => {:each, :result}})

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
              "request_id" => :id,
              "role" => :role,
              "status" => :status,
              "stop_reason" => :stop,
              "stop_details" => :typed,
              "diagnostics" => :diagnostics,
              "input_transformations" => {:each, :typed},
              "container" => :container,
              "annotation" => :citation,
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
              "code" => :error_code,
              "error" => :error
            })

  @schema %{
    "type" => {:each, :type},
    "format" => :schema_format,
    "$schema" => :schema_uri,
    "$ref" => :pointer,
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

  # The same keywords, with `enum` and `const` masked at every depth.
  @output_schema @schema
                 |> Map.merge(%{"enum" => {:each, :mask}, "const" => :mask})
                 |> Map.new(fn
                   {keyword, :schema} -> {keyword, :output_schema}
                   {keyword, {kind, :schema}} -> {keyword, {kind, :output_schema}}
                   other -> other
                 end)

  @fields %{
    request: @request,
    response: @response,
    block: @block,
    result: @result,
    schema: @schema,
    output_schema: @output_schema,
    cache_control: @cache_control,
    typed: %{"type" => :type},
    source: %{
      "type" => :type,
      "media_type" => :media_type,
      "content" => {:each, :result},
      "file_id" => :id
    },
    caller: %{"type" => :type, "tool_id" => :id, "caller_id" => :id},
    action: %{"type" => :type, "sources" => {:each, :typed}},
    citation: %{
      "type" => :type,
      "file_id" => :id,
      "container_id" => :id,
      "url_citation" => :citation,
      "index" => :number,
      "start_index" => :number,
      "end_index" => :number,
      "document_index" => :number,
      "search_result_index" => :number,
      "start_char_index" => :number,
      "end_char_index" => :number,
      "start_block_index" => :number,
      "end_block_index" => :number,
      "start_page_number" => :number,
      "end_page_number" => :number
    },
    container: %{"type" => :type, "id" => :id, "skills" => {:each, :typed}},
    diagnostics: %{"type" => :type, "cache_miss_reason" => :typed},
    tool_call: %{
      "type" => :type,
      "id" => :id,
      "index" => :number,
      "function" => :function,
      "custom" => :function
    },
    function: %{"name" => :tool_name, "arguments" => :arguments},
    tool: %{
      "type" => :type,
      "name" => :tool_name,
      "input_schema" => :schema,
      "parameters" => :schema,
      "output_schema" => :output_schema,
      "function" => :tool,
      "tools" => {:each, :tool},
      "format" => :format,
      "allowed_callers" => {:each, :type},
      "container" => :container,
      "environment" => :typed,
      "user_location" => :typed,
      "cache_control" => :cache_control,
      "max_uses" => :number
    },
    tool_choice: %{
      "type" => :type,
      "name" => :tool_name,
      "function" => :tool_choice,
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
    format: %{"type" => :type, "schema" => :output_schema, "json_schema" => :format},
    delta: %{
      "type" => :type,
      "role" => :role,
      "stop_reason" => :stop,
      "stop_details" => :typed,
      "container" => :container,
      "citation" => :citation,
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
    error: %{"type" => :type, "code" => :error_code},
    usage: %{"service_tier" => :tier, "speed" => :tier, "type" => :type, "model" => :model}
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
  def field(spec, %{"type" => type}, "name")
      when spec in [:block, :result] and type in @call_types,
      do: :tool_name

  def field(spec, %{"type" => "tool_reference"}, "tool_name") when spec in [:block, :result],
    do: :tool_name

  def field(:block, %{"role" => "function"}, "name"), do: :tool_name

  # Only a message has calls in its content. A tool's answer can come in a block
  # of any type, one added later included, or in one without a type that names
  # the call it answers.
  def field(:block, block, field) when field in ["content", "summary"] do
    if block["type"] in [nil, "message"] and block["role"] not in ["tool", "function"] and
         not Enum.any?(~w(tool_use_id tool_call_id call_id), &is_map_key(block, &1)),
       do: {:each, :block},
       else: {:each, :result}
  end

  def field(spec, %{"type" => type}, "arguments")
      when spec in [:block, :response] and type in @argument_types,
      do: :arguments

  def field(:response, %{"type" => type}, "delta") when type in @argument_deltas, do: :arguments

  # The program a code interpreter ran, where other events have an error code.
  def field(:response, %{"type" => "response.code_interpreter_call_code.done"}, "code"),
    do: :mask

  # Usage is measurement all the way down, and providers add counters freely.
  def field(:usage, _object, field), do: Map.get(@fields.usage, field, {:each, :usage})

  def field(spec, _object, field) do
    case @fields do
      %{^spec => %{^field => inner}} -> inner
      _unlisted -> :mask
    end
  end

  @doc """
  Whether `field` is one the table names for `object`, so the name itself is
  the protocol's. Usage accepts any field but names only a few.
  """
  @spec listed?(spec :: spec(), object :: map(), field :: String.t()) :: boolean()
  def listed?(:usage, _object, field), do: is_map_key(@fields.usage, field)
  def listed?(spec, object, field), do: field(spec, object, field) != :mask

  @doc "Whether a string or number may stay as it is at `spec`."
  @spec keep?(spec :: spec(), value :: String.t() | number()) :: boolean()
  def keep?(:error_code, code) when is_integer(code), do: abs(code) < 100_000
  def keep?(spec, number) when is_number(number), do: spec in [:number, :usage, :literal]
  def keep?(:type, type), do: type in @words.type or undated(type) in @option_types

  # Some gateways send the HTTP status as a string.
  def keep?(:error_code, code), do: code in @words.error_code or code =~ ~r/\A[1-5][0-9]{2}\z/

  def keep?(:model, model),
    do: model =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*(?::[A-Za-z0-9._-]+|@[0-9]{8})?(?:\[1m\])?\z/

  def keep?(:tool_name, name), do: name =~ ~r/\A[A-Za-z0-9_-]{1,128}\z/

  def keep?(:version, version),
    do: version =~ ~r/\A(?:vertex-|bedrock-)?[0-9]{4}-[0-9]{2}-[0-9]{2}\z/

  def keep?(:beta, beta), do: beta =~ ~r/\A[a-z0-9-]+-[0-9]{4}-[0-9]{2}-[0-9]{2}\z/
  def keep?(:literal, _authored), do: true
  def keep?(spec, word), do: word in Map.get(@words, spec, [])

  @doc """
  The part of an id that says who minted it, such as `toolu_` or `resp_ixway_`,
  or `""` when the id doesn't start with a known prefix.
  """
  @spec id_prefix(id :: String.t()) :: String.t()
  def id_prefix(id), do: Enum.find(@id_prefixes, "", &String.starts_with?(id, &1))

  @doc "Whether an SSE `event:` name is one the protocols define."
  @spec event?(name :: String.t()) :: boolean()
  def event?(name), do: name in @event_types

  # Tools and context edits are versioned by date, as `bash_20250124` or
  # `web_search_2025_08_26`.
  defp undated(type) do
    case Regex.run(~r/\A(.+?)_[0-9]{4}(_?)[0-9]{2}\2[0-9]{2}\z/, type) do
      [_type, name, _separator] -> name
      nil -> type
    end
  end
end
