defmodule Ixway.Observe.Accretion.Stored do
  @moduledoc "Reads the request, capture and stored tool evidence used to reconstruct a thread."

  import Ecto.Query

  alias Ixway.Observe.{CaptureBody, Extract, NestedToolCalls, ToolCalls}
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.Repo

  # Conversation accretion is in-thread only. Explicitly selected auxiliary
  # classes get isolated analysis lanes, never a monitor transcript in the
  # main conversation. Classification and financial attribution stay intact.
  #
  # An interrupted stream is excluded for the same reason: the response
  # is incomplete, so accreting it writes a truncated assistant turn the next
  # request will not match, turning one aborted generation into a permanent
  # thread divergence. Its tokens are still billed and attributed, landing in
  # the agent's residual, which is what the waste report reads.
  #
  # An embeddings request is `utility` too, but never a transcript, even for an
  # auxiliary lane: its captured `input` reads as a Responses conversation,
  # and accreting it would hand indexed source chunks to a labeler (ADR-0293).
  @doc "Checks thread membership, auxiliary consent, interruption and prior accretion before reading a body."
  @spec accretable?(request :: map()) :: boolean()
  def accretable?(request) do
    (request[:in_thread] == true or
       (Eligibility.auxiliary_enabled?(request[:request_class]) and
          request[:request_subclass] != "embedding" and
          Extract.configured_backend() != :off)) and request[:interrupted] != true and
      not is_nil(request[:derived_session_id]) and is_nil(request[:accreted_at])
  end

  # The single loader for the accretion-input shape, shared with `Derive` —
  # it and the private twin it replaced drifted once already (`completed_at`
  # was added to one copy and not the other, resurrecting the arrival-stamped
  # span defect the field exists to fix).
  #
  # `body: :if_accretable` leaves the body out of a request `accrete/2` will
  # skip anyway — already accreted, interrupted, or not in a thread — rather
  # than reassembling and decoding a body nobody reads.
  # `body: :none` leaves it out entirely, for `accrete_stored/2`, which reads
  # it only when the stored blocks cannot answer (ADR-0146). Either way the
  # request says whether a capture exists and how many messages its walk
  # read, which is what decides that.
  @doc "Fetches the settlement row, optionally deferring or skipping capture reassembly."
  @spec load_for_accretion(request_id :: Ecto.UUID.t(), opts :: keyword()) :: map() | nil
  def load_for_accretion(request_id, opts \\ []) do
    Repo.one(
      from r in "gateway_requests",
        left_join: c in "raw_captures",
        on: c.gateway_request_id == r.id,
        left_join: s in "block_sequences",
        on: s.gateway_request_id == r.id,
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: %{
          id: type(r.id, Ecto.UUID),
          agent_id: r.agent_id,
          # Stored since the header vocabulary was written and read by nothing
          # until ADR-0113: the client's own statement of which actor spawned
          # this one, which is what lets a harness nest its agents without
          # ixway having to recognize its spawn tool.
          parent_agent_id: r.parent_agent_id,
          in_thread: r.in_thread,
          request_class: r.request_class,
          request_subclass: r.request_subclass,
          interrupted: r.interrupted,
          derived_session_id: type(r.derived_session_id, Ecto.UUID),
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          # A parent named by `previous_response_id` is continued,
          # not replayed.
          prefix_link: r.prefix_link,
          # ...or named by it, when that parent could not price this request:
          # its thread is still the one continued.
          previous_response_bridge:
            fragment("? ->> 'previous_response_bridge'", r.prefix_break_detail),
          # ...or priced against an ancestor up the named chain, when the
          # named parent's prompt was larger: the named one is continued.
          previous_response_named:
            fragment("? -> 'previous_response_via' ->> -1", r.prefix_break_detail),
          # ADR-0282: what a break root's thread continues.
          prefix_break: r.prefix_break,
          thread_reference_id: fragment("? ->> 'reference_id'", r.prefix_break_detail),
          requested_at: type(r.requested_at, :utc_datetime_usec),
          # The agent span's far end. `requested_at` alone leaves a subagent
          # that made one 60s call reporting a span of zero.
          completed_at: type(r.completed_at, :utc_datetime_usec),
          accreted_at: r.accreted_at,
          captured: not is_nil(c.id),
          message_count: s.message_count,
          # ADR-0082: `Advisory.maybe_schedule/1` reads the settled intent off
          # this, the same field `Ixway.Observe.Routing` reads by fragment.
          routing_decision: r.routing_decision,
          # ...and keys its cache by the client-asserted session, the identity
          # the router's `context.session_id` reads at lookup time. It is not
          # `derived_session_id` (the plane's own reconstruction, above), and
          # it was missing from this select when the worker switched fields —
          # a `KeyError` in the derive job on every advisory-intent request,
          # invisible to the suite because nothing drove the real load.
          session_id: r.session_id,
          # Generated ids die with this request and cannot key a verdict a
          # later request reads. Both advisory schedulers need the source to
          # keep that work out of their queues without another ledger query.
          session_source: r.session_source
        }
    )
    |> attach_body(opts[:body])
  end

  defp attach_body(nil, _when), do: nil

  defp attach_body(request, :none), do: request

  defp attach_body(request, :if_accretable) do
    if accretable?(request),
      do: attach_body(request, :always),
      else: Map.merge(request, %{raw_body: nil, body: %{}})
  end

  defp attach_body(request, _always) do
    raw = if request.captured, do: captured_body(request.id)
    Map.merge(request, %{raw_body: raw, body: decode(raw)})
  end

  # Inline on captures written before ADR-0144, chunked after: read through
  # `CaptureBody`, which answers either.
  defp captured_body(request_id) do
    from(c in "raw_captures",
      where: c.gateway_request_id == type(^request_id, :binary_id),
      select: %{
        request_body: c.request_body,
        request_chunks: c.request_chunks,
        request_sha256: c.request_sha256,
        gateway_request_id: type(c.gateway_request_id, Ecto.UUID)
      }
    )
    |> Repo.one()
    |> case do
      nil -> nil
      capture -> CaptureBody.request_body(capture)
    end
  end

  defp decode(nil), do: %{}

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = decoded} -> decoded
      _undecodable -> %{}
    end
  end

  # The capture path, for what the stored blocks could not answer. The body
  # read is recorded on the request, since `unreadable?/2` asks whether one
  # was there.
  @doc "Reads a deferred capture through the logical body reader and decodes its message source."
  @spec read_body(request :: map()) :: map()
  def read_body(request), do: attach_body(request, :always)

  # Tool halves for messages minted from another request's blocks. Content
  # that was not kept loses only its call, as in `stored_source/3`.
  @doc "Recovers tools on inherited messages, retaining any partial metadata when no capture can help."
  @spec inherit_tools(messages :: [map()], captured? :: boolean() | nil) :: [map()]
  def inherit_tools([], _captured?), do: []

  def inherit_tools(messages, captured?) do
    case stored_tools(messages, captured? == true) do
      {:ok, tools} ->
        attach_tools(messages, 0, tools)

      :unavailable ->
        {:ok, tools} = stored_tools(messages, false)
        attach_tools(messages, 0, tools)
    end
  end

  @doc "Loads tool metadata for the new suffix, requesting a capture fallback if required."
  @spec with_tools(messages :: [map()], from :: non_neg_integer(), captured? :: boolean()) ::
          {:ok, [map()]} | :unavailable
  def with_tools(messages, from, captured?) do
    with {:ok, tools} <- stored_tools(Enum.drop(messages, from), captured?) do
      {:ok, attach_tools(messages, from, tools)}
    end
  end

  # `ToolCalls.extract/2`'s block types, Anthropic server tools included
  # (`ToolCalls.server_result_types/0`).
  @tool_block_types ~w(tool_use tool_result mcp_tool_use mcp_tool_result mcp_call
                       server_tool_use web_search_tool_result web_fetch_tool_result
                       code_execution_tool_result bash_code_execution_tool_result
                       text_editor_code_execution_tool_result tool_search_tool_result
                       web_search_call)
  @provider_use_types ~w(mcp_tool_use mcp_call server_tool_use web_search_call)
  @provider_result_types ~w(mcp_tool_result web_search_tool_result web_fetch_tool_result
                            code_execution_tool_result bash_code_execution_tool_result
                            text_editor_code_execution_tool_result tool_search_tool_result)

  # The tool halves of these messages, from their blocks' stored canonical
  # content — which keeps every key `ToolCalls.extract/2` reads, since only
  # `cache_control`, `caller` and nil values are dropped.
  #
  # A block whose content was not stored answers from the call metadata
  # settlement kept beside its identity (ADR-0278). One that has neither is
  # left to the capture when there is one; without a capture nothing else
  # can answer, so the message is still minted and only that call is lost.
  defp stored_tools(messages, captured?) do
    hashes =
      for %{blocks: blocks} <- messages,
          %{block_type: type, hash: hash} <- blocks,
          type in @tool_block_types,
          uniq: true,
          do: hash

    stored =
      if hashes == [] do
        %{}
      else
        Repo.all(
          from c in "content_blocks",
            where: c.hash in ^hashes,
            select:
              {c.hash,
               %{
                 block_type: c.block_type,
                 content: c.content,
                 tool_name: c.tool_name,
                 call_id: c.tool_call_id,
                 is_error: c.tool_is_error,
                 prompt_sha256s: c.tool_prompt_sha256s,
                 input_sha256: c.tool_input_sha256,
                 result_sha256: c.tool_result_sha256,
                 program_complete: c.tool_program_complete,
                 nested_names: c.tool_nested_names,
                 nested_input_sha256s: c.tool_nested_input_sha256s,
                 script_status: c.tool_script_status,
                 step_errors: c.tool_step_errors,
                 invoked_kind: c.invoked_kind,
                 invoked_name: c.invoked_name
               }}
        )
        |> Map.new()
      end

    Enum.reduce_while(hashes, {:ok, %{}}, fn hash, {:ok, acc} ->
      case stored_tool(Map.get(stored, hash), captured?) do
        :unavailable -> {:halt, :unavailable}
        tool -> {:cont, {:ok, Map.put(acc, hash, tool)}}
      end
    end)
  end

  # Stored content is canonical, and canonical form drops the dialect's
  # outcome sidecar (`ToolCalls.extract/2`), so a result settled with call
  # metadata answers its error state from the flag settlement derived rather
  # than re-reading the content under the Anthropic convention.
  defp stored_tool(%{block_type: type, content: content} = row, _captured?)
       when is_binary(content) do
    case ToolCalls.extract(type, Jason.decode!(content)) do
      %{result_of: _id} = tool when is_binary(row.call_id) -> %{tool | is_error: row.is_error}
      tool -> tool
    end
  end

  defp stored_tool(%{block_type: "tool_use", call_id: id} = row, _captured?) when is_binary(id),
    do: %{
      use_id: id,
      name: row.tool_name,
      prompt_sha256s: row.prompt_sha256s,
      input_sha256: row.input_sha256,
      program: row |> NestedToolCalls.from_columns() |> elem(0),
      invoked: stored_invocation(row)
    }

  # Provider-executed MCP calls, server tools and hosted web searches.
  # `tool_name` was stored already qualified (MCP), as sent (server tools) or
  # as `web_search`. An `mcp_call` or `web_search_call` answered in the same
  # item stored a result digest, which is what says it carried a result half.
  defp stored_tool(%{block_type: type, call_id: id} = row, _captured?)
       when type in @provider_use_types and is_binary(id) do
    use = %{
      use_id: id,
      name: row.tool_name,
      prompt_sha256s: nil,
      input_sha256: row.input_sha256,
      program: nil,
      invoked: nil
    }

    if type in ["mcp_call", "web_search_call"] and is_binary(row.result_sha256),
      do:
        Map.merge(use, %{
          result_of: id,
          is_error: row.is_error,
          result_sha256: row.result_sha256,
          script: nil
        }),
      else: use
  end

  defp stored_tool(%{block_type: type, call_id: id} = row, _captured?)
       when type in @provider_result_types and is_binary(id),
       do: %{result_of: id, is_error: row.is_error, result_sha256: row.result_sha256, script: nil}

  # `is_error` stays NULL when settlement could not tell (a Responses output
  # in no recognised convention): unknown, which every reader treats as
  # abstaining, never as success.
  defp stored_tool(%{block_type: "tool_result", call_id: id} = row, _captured?)
       when is_binary(id),
       do: %{
         result_of: id,
         is_error: row.is_error,
         result_sha256: row.result_sha256,
         script: row |> NestedToolCalls.from_columns() |> elem(1)
       }

  defp stored_tool(_gone, true), do: :unavailable
  defp stored_tool(_gone, _captured?), do: nil

  defp stored_invocation(%{invoked_kind: kind, invoked_name: name})
       when is_binary(kind) and is_binary(name),
       do: %{kind: kind, name: name}

  defp stored_invocation(_row), do: nil

  defp attach_tools(messages, from, tools) do
    Enum.map(messages, fn
      %{index: index} = message when index >= from ->
        %{message | blocks: Enum.map(message.blocks, &%{&1 | tool: Map.get(tools, &1.hash)})}

      message ->
        message
    end)
  end
end
