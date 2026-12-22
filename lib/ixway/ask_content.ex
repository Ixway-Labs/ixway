defmodule Ixway.AskContent do
  @moduledoc """
  Stored content for Ask's `get_content` tool (ADR-0138) — the one place a
  question may read a prompt or a tool call's bytes, and only after the
  operator allowed it (`ask.include_content`, checked by the caller on
  every call).

  ## A row, never a hash

  A reference names a row the query surface publishes and the model has
  already been shown: `{:tool_call, id, :input | :result}` or
  `{:turn, id}` (the prompt that opened it). Never a block hash. Blocks are
  content-addressed and shared across every request and tenant that sent
  the same bytes (`Ixway.Observe.ContentBlock`), so a hash has no owner a
  scope could be checked against — and a hash is itself a disclosure: it
  confirms a guess at any short prompt. ADR-0068 keeps hashes structurally
  absent from the published views for that reason, for every reader, and
  this does not publish them.

  ## Scope is the query surface's

  `read/3` first runs a fixed spec for that one row through
  `Ixway.Query.run/3` under the caller's `Ixway.Query.Scope` — the planner
  injects the tenant predicate there, unconditionally — and reads nothing
  when the row does not come back. Only then does it resolve the row's
  blocks and read them from the primary. When roles narrow a scope, this
  narrows with it, because it asks the same function every other read asks.
  The row must also fall inside `query.max_window_days`, the window every
  Ask read is bound by.

  This module sits outside `Ixway.Ask.*` on purpose, as
  `Ixway.AskQuestions` does for the audit row: `.reach.exs` forbids the loop
  a primary read, and the one it is allowed is here, behind the check.

  ## What comes back

  Each block in thread order, with a `status` — `retained`, `not retained`
  (the key's capture policy never kept it) or `forgotten` (retention swept
  it) — and its text: a text or thinking block's text, a tool call's name
  and arguments, a tool result's text parts. An image or a document is
  named and never sent; its payload is base64, not something to read. The
  whole read is bounded by `max_bytes` (#{8 * 1024} by default), cut on a
  character boundary and marked `truncated` where it bit. Stored bodies
  are the redacted ones (ADR-0076): a credential never reaches this far.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Observe.ContentBlock
  alias Ixway.Operator.Settings
  alias Ixway.Query
  alias Ixway.Query.{ReadPolicy, Scope, Spec}
  alias Ixway.Repo

  @max_bytes 8 * 1024

  @type ref ::
          {:tool_call, Ecto.UUID.t(), :input | :result}
          | {:turn, Ecto.UUID.t()}
          | {:turn_response, Ecto.UUID.t()}

  @type block :: %{
          position: non_neg_integer(),
          type: String.t() | nil,
          status: String.t(),
          bytes: non_neg_integer() | nil,
          text: String.t() | nil,
          truncated: boolean()
        }

  @type content :: %{
          required(:blocks) => [block()],
          required(:bytes_returned) => non_neg_integer(),
          required(:truncated) => boolean(),
          required(:offset) => non_neg_integer(),
          required(:next_offset) => non_neg_integer() | nil,
          required(:total_bytes) => non_neg_integer(),
          required(:block_offset) => non_neg_integer(),
          required(:blocks_total) => non_neg_integer(),
          required(:next_block_offset) => non_neg_integer() | nil,
          optional(:selection_truncated) => boolean()
        }

  @type reason :: :not_found | :no_block | {:query, term()}

  @doc "The most bytes one read returns unless the caller says otherwise."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The content behind `ref`, when `scope` can see its row. Returns the spec
  the reachability check ran either way, so the read is cited like a query.
  """
  @spec read(scope :: Scope.t(), ref :: ref(), opts :: keyword()) ::
          {:ok, content(), spec :: map()} | {:error, reason(), spec :: map()}
  def read(%Scope{} = scope, ref, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)
    offset = Keyword.get(opts, :offset, 0)
    block_offset = Keyword.get(opts, :block_offset, 0)
    spec = reach_spec(ref, now)

    scope = Scope.refresh(scope)

    result =
      if(scope.content and content_allowed?(),
        do: Query.run(spec, scope, now: now),
        else: {:ok, %{rows: [], spec: nil}}
      )

    read_result(result, scope, ref, spec, now, max_bytes, offset, block_offset)
  end

  defp read_result(
         {:ok, %{rows: [_ | _]} = result},
         scope,
         ref,
         _spec,
         now,
         max_bytes,
         offset,
         block_offset
       ),
       do:
         read_blocks(
           hashes(ref, scope, now),
           scope,
           ref,
           Spec.to_map(result.spec),
           now,
           max_bytes,
           offset,
           block_offset
         )

  defp read_result(
         {:ok, %{spec: nil}},
         _scope,
         _ref,
         spec,
         _now,
         _max_bytes,
         _offset,
         _block_offset
       ),
       do: {:error, :not_found, spec}

  defp read_result({:ok, result}, _scope, _ref, _spec, _now, _max_bytes, _offset, _block_offset),
    do: {:error, :not_found, Spec.to_map(result.spec)}

  defp read_result(
         {:error, reason},
         _scope,
         _ref,
         spec,
         _now,
         _max_bytes,
         _offset,
         _block_offset
       ),
       do: {:error, {:query, reason}, spec}

  defp read_blocks(
         {hashes, selection_truncated},
         scope,
         ref,
         cited,
         now,
         max_bytes,
         offset,
         block_offset
       ) do
    case read_blocks(hashes, scope, ref, cited, now, max_bytes, offset, block_offset) do
      {:ok, content, cited} ->
        {:ok,
         Map.merge(content, %{
           selection_truncated: selection_truncated,
           truncated: content.truncated or selection_truncated
         }), cited}

      other ->
        other
    end
  end

  defp read_blocks([], _scope, _ref, cited, _now, _max_bytes, _offset, _block_offset),
    do: {:error, :no_block, cited}

  defp read_blocks(hashes, scope, ref, cited, now, max_bytes, offset, block_offset) do
    if scope.system or match?({:turn_response, _}, ref) or captured_reference?(scope, ref, now),
      do: deliver_blocks(render(hashes, max_bytes, offset, block_offset), scope, ref, cited),
      else: {:error, :not_found, cited}
  end

  defp deliver_blocks(content, scope, ref, cited) do
    if Scope.current?(scope) and content_allowed?() do
      Access.audit(scope.caller, :content_read, id(ref), :allowed)
      {:ok, content, cited}
    else
      Access.audit(scope.caller, :content_read, id(ref), :denied)
      {:error, :not_found, cited}
    end
  end

  defp content_allowed? do
    policy = ReadPolicy.current()
    policy["ask.include_content"] and policy["query.prose_visible"]
  end

  @doc "The window a reference must fall inside, in days (`query.max_window_days`)."
  @spec window_days() :: pos_integer()
  def window_days, do: Settings.value!("query.max_window_days")

  ## Reachability

  defp reach_spec(ref, now) do
    %{
      "from" => entity(ref),
      "time_range" => %{
        "from" => now |> DateTime.add(-window_days(), :day) |> DateTime.to_iso8601(),
        "to" => now |> DateTime.add(1, :minute) |> DateTime.to_iso8601()
      },
      "where" => %{"id" => %{"eq" => id(ref)}},
      "limit" => 1
    }
  end

  defp entity({:tool_call, _id, _part}), do: "tool_calls"
  defp entity({:turn, _id}), do: "turns"
  defp entity({:turn_response, _id}), do: "turns"

  defp id({:tool_call, id, _part}), do: id
  defp id({:turn, id}), do: id
  defp id({:turn_response, id}), do: id

  # Content-addressed bytes retained by another occurrence confer no right
  # on this reference. A captured minting request is conservative provenance;
  # ambiguous legacy references remain undisclosed to account callers.
  defp captured_reference?(scope, ref, now) do
    message_id =
      case ref do
        {:turn, id} ->
          id

        {:tool_call, id, part} ->
          column = if part == :input, do: :use_message_id, else: :result_message_id

          Repo.one(
            from tc in "tool_calls",
              where: tc.id == type(^id, :binary_id),
              select: type(field(tc, ^column), :binary_id)
          )
      end

    request_id =
      if message_id,
        do:
          Repo.one(
            from m in "messages",
              where: m.id == type(^message_id, :binary_id),
              select: type(m.first_request_id, :binary_id)
          )

    if request_id do
      captured =
        Repo.exists?(
          from c in "raw_captures", where: c.gateway_request_id == type(^request_id, :binary_id)
        )

      spec = %{
        "from" => "requests",
        "time_range" => %{
          "from" => DateTime.to_iso8601(DateTime.add(now, -window_days() * 86_400, :second)),
          "to" => DateTime.to_iso8601(now)
        },
        "where" => %{"id" => %{"eq" => request_id}},
        "limit" => 1
      }

      captured and match?({:ok, %{rows: [_ | _]}}, Query.run(spec, scope, now: now))
    else
      false
    end
  end

  ## Blocks

  defp hashes({:turn_response, id}, scope, now) do
    # Only the opening message's actor may supply this turn's response.
    # Capture provenance is checked per response message, not on the prompt:
    # a retained copy from another request does not confer content access.
    rows =
      Repo.all(
        from m in "messages",
          join: opening in "messages",
          on: opening.id == type(^id, :binary_id),
          join: mb in "message_blocks",
          on: mb.message_id == m.id,
          where:
            m.turn_id == opening.id and m.agent_id == opening.agent_id and m.role == "assistant",
          order_by: [asc: m.seq, asc: mb.position],
          limit: 1001,
          select: {type(m.first_request_id, :binary_id), mb.block_hash}
      )

    selection_truncated = length(rows) > 1000
    rows = Enum.take(rows, 1000)
    request_ids = rows |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if scope.system do
      {Enum.map(rows, &elem(&1, 1)), selection_truncated}
    else
      spec =
        reach_spec({:turn, id}, now)
        |> Map.put("from", "requests")
        |> Map.put("where", %{"id" => %{"in" => request_ids}})
        |> Map.put("limit", 1000)

      {visible, authorization_truncated} =
        case Query.run(spec, scope, now: now) do
          {:ok, result} -> {Enum.map(result.rows, & &1["id"]), result.more or result.truncated}
          _ -> {[], true}
        end

      captured =
        Repo.all(
          from c in "raw_captures",
            where: c.gateway_request_id in type(^visible, {:array, :binary_id}),
            select: type(c.gateway_request_id, :binary_id)
        )
        |> MapSet.new()

      {for({request, hash} <- rows, MapSet.member?(captured, request), do: hash),
       selection_truncated or authorization_truncated}
    end
  end

  defp hashes(ref, _scope, _now), do: hashes(ref)

  defp hashes({:tool_call, id, part}) do
    column = if part == :input, do: :use_block_hash, else: :result_block_hash

    from(tc in "tool_calls",
      where: tc.id == type(^id, :binary_id),
      select: field(tc, ^column)
    )
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
  end

  # A turn's id is its boundary message's (ADR-0074): the prompt is that
  # message's blocks, in the order the client sent them.
  defp hashes({:turn, id}) do
    from(mb in "message_blocks",
      where: mb.message_id == type(^id, :binary_id),
      order_by: mb.position,
      select: mb.block_hash
    )
    |> Repo.all()
  end

  defp render(hashes, max_bytes, offset, block_offset) do
    blocks_total = length(hashes)
    page = hashes |> Enum.with_index() |> Enum.drop(block_offset) |> Enum.take(40)
    hashes = Enum.map(page, &elem(&1, 0))

    stored =
      from(c in ContentBlock,
        where: c.hash in ^Enum.uniq(hashes),
        select:
          {c.hash,
           %{
             type: c.block_type,
             bytes: c.byte_len,
             content: c.content,
             omitted: c.content_omitted,
             forgotten_at: c.content_forgotten_at
           }}
      )
      |> Repo.all()
      |> Map.new()

    {blocks, {used, skipped, total}} =
      page
      |> Enum.map_reduce({0, 0, 0}, fn {hash, position}, {used, skipped, total} ->
        raw = block(position, Map.get(stored, hash), 2_147_483_647)
        text = raw.text || ""
        to_skip = min(max(offset - total, 0), byte_size(text))
        tail = binary_part(text, to_skip, byte_size(text) - to_skip) |> whole_suffix()
        actually_skipped = byte_size(text) - byte_size(tail)
        {shown, truncated} = cut(tail, max(max_bytes - used, 0))
        shown_block = %{raw | text: if(raw.text, do: shown, else: nil), truncated: truncated}

        {shown_block,
         {used + byte_size(shown), skipped + actually_skipped, total + byte_size(text)}}
      end)

    next_offset = skipped + used

    next_block_offset =
      if block_offset + length(page) < blocks_total, do: block_offset + length(page), else: nil

    %{
      blocks: blocks,
      bytes_returned: used,
      truncated: next_offset < total or not is_nil(next_block_offset),
      offset: offset,
      next_offset: if(next_offset < total, do: next_offset, else: nil),
      total_bytes: total,
      block_offset: block_offset,
      blocks_total: blocks_total,
      next_block_offset: next_block_offset
    }
  end

  defp whole_suffix(text) do
    if String.valid?(text),
      do: text,
      else: whole_suffix(binary_part(text, 1, byte_size(text) - 1))
  end

  defp block(position, nil, _budget),
    do: %{
      position: position,
      type: nil,
      status: "missing",
      bytes: nil,
      text: nil,
      truncated: false
    }

  defp block(position, %{forgotten_at: %DateTime{}} = row, _budget),
    do: base(position, row, "forgotten")

  defp block(position, %{content: content, omitted: false} = row, budget)
       when is_binary(content) do
    {text, truncated} = content |> readable() |> cut(budget)
    %{base(position, row, "retained") | text: text, truncated: truncated}
  end

  defp block(position, row, _budget), do: base(position, row, "not retained")

  defp base(position, row, status),
    do: %{
      position: position,
      type: row.type,
      status: status,
      bytes: row.bytes,
      text: nil,
      truncated: false
    }

  ## Reading a canonical block

  # Stored content is the block's canonical JSON (`Ixway.Observe.Blocks.Store`),
  # Anthropic-shaped for every dialect (ADR-0113).
  defp readable(content) do
    case Jason.decode(content) do
      {:ok, %{} = canonical} -> text(canonical)
      _not_a_block -> if String.valid?(content), do: content, else: "[binary content, not shown]"
    end
  end

  defp text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp text(%{"type" => "thinking", "thinking" => text}) when is_binary(text), do: text

  defp text(%{"type" => type, "name" => name} = block)
       when type in ~w(tool_use server_tool_use mcp_tool_use) and is_binary(name),
       do: name <> " " <> Jason.encode!(Map.get(block, "input") || %{})

  defp text(%{"type" => type} = block) when type in ~w(tool_result server_tool_result),
    do: result_text(Map.get(block, "content"))

  defp text(%{"type" => type}) when is_binary(type), do: "[#{type} block, not shown]"
  defp text(_other), do: "[block, not shown]"

  defp result_text(text) when is_binary(text), do: text

  defp result_text(parts) when is_list(parts) do
    Enum.map_join(parts, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"type" => type} when is_binary(type) -> "[#{type}, not shown]"
      _other -> "[part, not shown]"
    end)
  end

  defp result_text(nil), do: ""
  defp result_text(_other), do: "[result, not shown]"

  # A byte bound, never a split character: back off to the last whole one.
  defp cut(text, budget) when byte_size(text) <= budget, do: {text, false}
  defp cut(text, budget), do: {whole(binary_part(text, 0, budget)), true}

  defp whole(prefix) do
    if String.valid?(prefix),
      do: prefix,
      else: whole(binary_part(prefix, 0, byte_size(prefix) - 1))
  end
end
