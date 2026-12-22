defmodule Ixway.Observe.Routing.External.ThreadProjector do
  @moduledoc """
  Projects one accreted turn into the minimal `messages` array Switchyard's
  `/v1/decision` contract expects (ADR-0082 decision 5).

  `Ixway.Gateway.Routing.External.*` holds the `External` strategy, its
  `Cache`, its `Client` behaviour and `TargetKey`; this module and `Advisory`
  are the off-path projection only.

  Namespaced under `Ixway.Observe` rather than `Ixway.Gateway` on purpose:
  both this module and `Advisory` are background work off the request
  path — Postgres reads, and (through `Ixway.Security.Redact`) PII
  scrubbing — and `.reach.exs`'s iron rules forbid exactly that from
  anything under `Ixway.Gateway.*`. `Ixway.Observe` bare is in those rules'
  forbidden-caller lists; `Ixway.Observe.*` deliberately is not — see the
  comment above the Postgres rule in `.reach.exs` ("`Observe.emit/1` runs in
  the request process... everything below it is the async trace pipeline,
  which is exactly where inference belongs"). `Ixway.Observe.Routing`
  (the routing audit invariants) lives in this same namespace for the
  identical reason: a session/Postgres-scoped background check
  `Ixway.Gateway.*` isn't allowed to run itself.

  A turn's blocks come from storage, never from the live wire body, so this
  works whether or not `gateway.raw_capture` is on — block storage is
  independent of wire capture. `Ixway.Observe.Extract.Digest.load_turn/1` is
  the sibling query this one is modelled on: same join, same `seq`/`position`
  ordering, same "any block missing content is `:content_unavailable`" rule.

  Every text-bearing field is redacted through `Ixway.Security.Redact.redact/1`
  before this returns (ADR-0082 decision 6) — settlement's own redaction
  (ADR-0076) already removed credentials from what is stored; this removes
  PII from what leaves the process. Protocol identifiers projected by this
  module (`role`, tool-use `name`/`id`, and `tool_use_id`) are copied before
  the recursive tool-result walk; identically named fields inside arbitrary
  result data are ordinary text and are scrubbed.

  The block list is capped at `@max_blocks`, keeping the most recent —
  mirroring the `recent_window` bounding `Ixway.Gateway.Routing.Stage.Signals`
  already established, so this never scans or emits unbounded history.
  """

  import Ecto.Query

  alias Ixway.Observe.{ContentBlock, Message, MessageBlock}
  alias Ixway.Repo

  @max_blocks 64

  # `Ixway.Security.Redact` is the PII scrubber ADR-0082 decision 6 names —
  # pure regex, no inference, moved out of `Ixway.Intel` precisely so the
  # request-path and this off-path projector can both reach it. Resolved
  # through the same apply/3-on-a-configured-module seam `Advisory` uses for
  # `Cache`/`Client`, which is also what lets a test pin a different one.
  @default_redact Ixway.Security.Redact

  # Thinking is not something an external router needs to see, and keeping it
  # out mirrors `Digest.excluded_block_types/0`'s reasoning: it is legitimately
  # cleared from replayed history, so it must not gate this on content it may
  # never have.
  @excluded_block_types ~w(thinking redacted_thinking)

  @typedoc "One projected message: role plus its content blocks, JSON-safe."
  @type message :: %{String.t() => term()}

  @doc """
  Projects one turn's accreted messages, most-recent `#{@max_blocks}` blocks,
  redacted.

  `{:error, :not_found}` for a turn with no rows (deleted, or a bad id);
  `{:error, :content_unavailable}` for a turn whose kept blocks were never
  captured or have since been forgotten — the same no-capture posture
  `Digest.load_turn/1` takes, for the same reason: nothing to project.
  """
  @spec project(turn_id :: Ecto.UUID.t()) ::
          {:ok, [message()]} | {:error, :not_found | :content_unavailable}
  def project(turn_id) do
    case load_blocks(turn_id) do
      [] ->
        {:error, :not_found}

      rows ->
        kept = bound(rows)

        if Enum.any?(kept, &is_nil(&1.content)) do
          {:error, :content_unavailable}
        else
          {:ok, build(turn_id, kept)}
        end
    end
  end

  @doc """
  Projects the open turn of a settled request from its in-memory input
  blocks: the messages from the last user message that is more than tool
  results, most-recent `#{@max_blocks}` blocks, redacted.

  Settlement holds these blocks whether or not a body is stored, so this is
  the path that works with capture off (ADR-0283). The blocks carry the same
  canonical form `content_blocks.content` stores, so both paths build the
  same messages.
  """
  @spec from_blocks(blocks :: [Ixway.Observe.Block.t()]) ::
          {:ok, [message()]} | {:error, :not_found}
  def from_blocks(blocks) when is_list(blocks) do
    rows =
      for %{section: :messages} = block <- blocks,
          block.block_type not in @excluded_block_types,
          do: %{
            seq: block.message_index,
            role: block.role,
            content: block.canonical,
            block_type: block.block_type
          }

    case open_turn(rows) do
      [] -> {:error, :not_found}
      rows -> {:ok, build(nil, bound(rows))}
    end
  end

  # A user message that is only tool results continues the turn; any other
  # user message opens one.
  defp open_turn(rows) do
    boundary =
      rows
      |> Enum.filter(&(&1.role == "user" and &1.block_type != "tool_result"))
      |> List.last()

    if boundary, do: Enum.filter(rows, &(&1.seq >= boundary.seq)), else: rows
  end

  defp load_blocks(turn_id) do
    Repo.all(
      from m in Message,
        join: mb in MessageBlock,
        on: mb.message_id == m.id,
        join: c in ContentBlock,
        on: c.hash == mb.block_hash,
        where: m.turn_id == ^turn_id and c.block_type not in @excluded_block_types,
        order_by: [asc: m.seq, asc: mb.position],
        select: %{seq: m.seq, role: m.role, content: c.content, block_type: c.block_type}
    )
  end

  # Keeps the most recent blocks, matching `Signals`' `Enum.take(list,
  # -recent_window)` shape rather than scanning the whole turn.
  defp bound(rows) when length(rows) > @max_blocks, do: Enum.take(rows, -@max_blocks)
  defp bound(rows), do: rows

  defp build(turn_id, rows) do
    {messages, unmapped} =
      rows
      |> Enum.chunk_by(& &1.seq)
      |> Enum.map_reduce(0, fn [%{role: role} | _rest] = chunk, unmapped ->
        {blocks, chunk_unmapped} = Enum.map_reduce(chunk, 0, &project_block/2)
        {%{"role" => role, "content" => blocks}, unmapped + chunk_unmapped}
      end)

    report_unmapped(turn_id, unmapped)
    messages
  end

  defp project_block(%{content: content, block_type: "text"}, unmapped) do
    decoded = decode(content)
    {%{"type" => "text", "text" => redact_text(decoded["text"] || "")}, unmapped}
  end

  defp project_block(%{content: content, block_type: "tool_use"}, unmapped) do
    decoded = decode(content)

    block = %{
      "type" => "tool_use",
      "id" => decoded["id"],
      "name" => decoded["name"],
      # Switchyard's stage-router scorer walks tool calls and results and
      # pattern-matches their *text* against a curated error table — it does
      # not read call arguments. An empty input keeps the shape
      # without shipping call arguments off-path.
      "input" => %{}
    }

    {block, unmapped}
  end

  defp project_block(%{content: content, block_type: "tool_result"}, unmapped) do
    decoded = decode(content)

    block = %{
      "type" => "tool_result",
      "tool_use_id" => decoded["tool_use_id"],
      "content" => redact_result_content(decoded["content"])
    }

    {block, unmapped}
  end

  # Anything else passes through as plain text rather than being dropped
  # silently, and counts toward the unmapped total this projection logs.
  defp project_block(%{content: content}, unmapped) do
    decoded = decode(content)
    text = decoded["text"] || decoded["thinking"] || Jason.encode!(decoded)
    {%{"type" => "text", "text" => redact_text(text)}, unmapped + 1}
  end

  # Stored rows hold the canonical block as JSON; settlement holds it decoded.
  defp decode(content) when is_binary(content), do: Jason.decode!(content)
  defp decode(%{} = content), do: content

  defp redact_text(text) when is_binary(text), do: scrub(text)
  defp redact_text(other), do: other

  defp redact_result_content(content), do: redact_result_value(content)

  defp redact_result_value(text) when is_binary(text), do: scrub(text)

  defp redact_result_value(values) when is_list(values),
    do: Enum.map(values, &redact_result_value/1)

  defp redact_result_value(value) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      if opaque_payload_field?(value, key) do
        {key, nested}
      else
        {key, redact_result_value(nested)}
      end
    end)
  end

  defp redact_result_value(value), do: value

  defp opaque_payload_field?(%{"type" => "base64"}, "data"), do: true

  defp opaque_payload_field?(%{"format" => format}, "data") when is_binary(format), do: true

  defp opaque_payload_field?(%{"mimeType" => mime_type}, "data") when is_binary(mime_type),
    do: true

  defp opaque_payload_field?(%{"type" => type}, key)
       when type in ["image", "image_url", "input_image"] and key in ["image_url", "url"],
       do: true

  defp opaque_payload_field?(%{"type" => type}, "file_data")
       when type in ["file", "input_file"],
       do: true

  defp opaque_payload_field?(_value, _key), do: false

  defp scrub(text) do
    # Resolved from config so a test can pin a different scrubber.
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    {redacted, _counts} = apply(redact_module(), :redact, [text])
    redacted
  end

  defp redact_module do
    Application.get_env(:ixway, __MODULE__, [])[:redact] || @default_redact
  end

  defp report_unmapped(_turn_id, 0), do: :ok

  defp report_unmapped(turn_id, count) do
    :telemetry.execute(
      [:ixway, :observe, :routing, :external, :thread_projector, :unmapped_block_types],
      %{count: count},
      %{turn_id: turn_id}
    )
  end
end
