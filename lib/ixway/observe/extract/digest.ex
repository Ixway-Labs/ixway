defmodule Ixway.Observe.Extract.Digest do
  @moduledoc """
  The L0 turn digest: a ~3–4KB, LLM-ready rendering of one accreted turn —
  real user text, the ordered tool-call list, the detector candidates
  awaiting confirmation, the final assistant text.

  `sha256(digest)` is the memo key the whole labeling layer hangs off
  (ADR-0030), which imposes one iron constraint: the digest is a function of
  **content only**. No row ids, no timestamps, no unordered-map iteration —
  `mix ixway.reingest` re-mints every `binary_id`, so anything
  identity-shaped leaking into these bytes silently re-labels all of history.
  Ordering comes from `seq`/`position` sort keys in `load_turn/1`, and tool
  inputs render through a key-sorted JSON writer rather than `Jason.encode!`,
  whose map-iteration order is not contractual.

  The budget is signal-weighted rather than flat: errored calls, unusually
  large inputs, and size-dominant calls (the content-side proxy for
  token-dominance) carry 300–500-char excerpts; routine calls get one line.
  Accretion already stores each unique message once, so a turn's digest is
  that turn's delta by construction — unchanged system prompts and tool
  definitions never appear here. A bounded work-context section carries
  reported project metadata and environment facts separately; it is content,
  not authorization custody, and participates in the memo hash.

  Content retention is a precondition: a no-capture deployment gets
  `{:error, :content_unavailable}` and no digest, by design (ADR-0028's
  posture).

  The sampled call tier gets its own, smaller rendering:
  `load_call/1` + `build_call/1` digest one tool call — name, input, result,
  error state — under the same content-only constraint and its own version
  string, so the two memo spaces never collide.
  """

  import Ecto.Query

  alias Ixway.Observe.{
    Blocks,
    ContentBlock,
    Message,
    MessageBlock,
    RequestBlock,
    RequestRecord,
    ToolCall
  }

  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.Extract.{HarnessPrompt, WorkContext}
  alias Ixway.Repo

  # v3: `reminder_text?/1` learned `<local-command-caveat>` — real traffic
  # showed the caveat literal opening turns as its own constant text block,
  # which made 269 unrelated turns read as one "repeated task" and let the
  # boilerplate into digests' user text. The rule is part of these bytes, so
  # the version moves with it (a rule change is a re-label, ADR-0030).
  # v4 adds bounded work context and optional inferred project names.
  #
  # Harness-authored prompts (`HarnessPrompt`) render in their own section
  # and leave `## user`. The version deliberately does not move: the
  # section is emitted only when such a prompt is present, so every other
  # turn keeps byte-identical digests and its label, and the affected turns
  # re-key themselves because their bytes changed. Bumping the version
  # would re-label every turn of history to fix a minority.
  @version "ixway.turn-digest.v4"
  @call_version "ixway.call-digest.v1"

  # The harness-injection markers: text blocks opening with these are the
  # tooling talking, not the human. `<system-reminder>` is Claude Code's
  # context injection; `<local-command-caveat>`, `<command-name>`, and
  # `<local-command-stdout>` are its slash-command and local-command records
  # — boilerplate constant enough that each grouped hundreds of unrelated
  # turns on real traffic when treated as the user's words.
  #
  # Codex sends its context the same way, as user-role blocks ahead of the
  # person's words: `<environment_context>` (cwd, sandbox and approval
  # policy), the plugin catalogue, and the AGENTS.md instructions, in either
  # its tagged or headed form. Read as the user's text, the environment block alone keyed 845
  # unrelated demo turns into one "recurring task".
  @injection_markers [
    "<system-reminder>",
    "<local-command-caveat>",
    "<command-name>",
    "<local-command-stdout>",
    "<environment_context>",
    "<user_instructions>",
    "<recommended_plugins>",
    "# AGENTS.md instructions for "
  ]

  # Thinking is not part of a turn's legible "what" and is legitimately
  # cleared from replayed history, so it must not move the memo key.
  @excluded_block_types ~w(thinking redacted_thinking)

  @user_cap 1_200
  @final_cap 1_200
  @excerpt_cap 400
  @large_input_bytes 2_048
  @dominant_top 3
  @dominant_floor_bytes 1_024

  # A call digest labels one call, so its halves earn full sections rather
  # than the turn digest's one-line/excerpt budget.
  @call_input_cap 1_200
  @call_output_cap 1_200

  @doc """
  Block types a digest never sees, whichever tier built it.

  `load_turn/1` filters them out of its query; the ephemeral tier
  (`Ixway.Observe.Extract.Ephemeral`) filters the same list out of bytes it
  never stored. One definition, because the two must agree exactly: a digest
  that included thinking on one path and not the other would key two memo
  entries for one turn, and the tiers would stop sharing labels.
  """
  @spec excluded_block_types() :: [String.t()]
  def excluded_block_types, do: @excluded_block_types

  @typedoc "One accreted message: its role and decoded canonical blocks, in order."
  @type message :: %{optional(:work_context) => map(), role: String.t(), blocks: [map()]}

  @typedoc "One tool call's content, decoded and ready for `build_call/1`."
  @type call :: %{
          tool_use_id: String.t(),
          name: String.t(),
          input: map(),
          result: String.t() | nil,
          error?: boolean()
        }

  @doc """
  Loads one turn's messages in accreted order, ready for `build/1`.

  Ordering is pinned by `messages.seq` and `message_blocks.position` — the
  only place row-level data may influence the digest, as sort keys.
  """
  @spec load_turn(turn_id :: Ecto.UUID.t()) ::
          {:ok, [message()]} | {:error, :not_found | :content_unavailable}
  def load_turn(turn_id) do
    rows =
      Repo.all(
        from m in Message,
          join: mb in MessageBlock,
          on: mb.message_id == m.id,
          join: c in ContentBlock,
          on: c.hash == mb.block_hash,
          where: m.turn_id == ^turn_id and c.block_type not in @excluded_block_types,
          order_by: [asc: m.seq, asc: mb.position],
          select: %{seq: m.seq, role: m.role, content: c.content}
      )

    cond do
      rows == [] ->
        {:error, :not_found}

      Enum.any?(rows, &is_nil(&1.content)) ->
        {:error, :content_unavailable}

      true ->
        with {:ok, messages} <- auxiliary_messages(turn_id, group_messages(rows)) do
          context = WorkContext.load(turn_id)
          {:ok, Enum.map(messages, &Map.put(&1, :work_context, context))}
        end
    end
  end

  # A one-shot's response will never be replayed in another request. Read its
  # stored output directly, without inserting it into the input thread. Both
  # halves are the settlement-protected bytes; retention gaps cancel labeling.
  defp auxiliary_messages(turn_id, messages) do
    request =
      Repo.one(
        from m in Message,
          join: r in RequestRecord,
          on: r.id == m.first_request_id,
          where: m.id == ^turn_id,
          select: %{id: r.id, class: r.request_class}
      )

    if request && request.class in ["utility", "compaction"] do
      instructions =
        Repo.all(
          from b in Sequence.input_query(request.id),
            join: c in ContentBlock,
            on: c.hash == b.block_hash,
            where: b.section == "system",
            order_by: b.position,
            select: c.content
        )

      output =
        Repo.all(
          from b in RequestBlock,
            join: c in ContentBlock,
            on: c.hash == b.block_hash,
            where:
              b.gateway_request_id == ^request.id and b.direction == "output" and
                c.block_type not in @excluded_block_types,
            order_by: b.position,
            select: c.content
        )

      if Enum.any?(instructions ++ output, &is_nil/1) do
        {:error, :content_unavailable}
      else
        context = %{
          role: "system",
          auxiliary_class: request.class,
          blocks: Enum.map(instructions, &Jason.decode!/1)
        }

        {:ok, [context | messages] ++ response_messages(output)}
      end
    else
      {:ok, messages}
    end
  end

  defp response_messages([]), do: []

  defp response_messages(output),
    do: [%{role: "assistant", blocks: Enum.map(output, &Jason.decode!/1)}]

  @doc """
  Builds the digest — a pure, deterministic function of the given messages
  and detector candidates (candidates flow into the digest for the
  LLM to confirm and title, and folding them into these bytes means the memo
  key covers detector output — a detector change is a re-label, never a
  stale product set behind an unchanged hash). Candidates render as kind,
  title, and refs only; their wire and row ids never reach the bytes.
  A preamble follows the leading work-context section so the labeler can
  still recover that section on provisional turns.
  """
  @spec build(messages :: [message()], candidates :: [map()], preamble :: String.t()) ::
          String.t()
  def build(messages, candidates \\ [], preamble \\ "") do
    calls = pair_calls(messages)

    IO.iodata_to_binary([
      WorkContext.render(WorkContext.from_messages(messages)),
      preamble,
      auxiliary_context(messages),
      @version,
      harness_section(messages),
      "\n\n## user\n",
      section(user_text(messages), @user_cap),
      "\n\n## calls\n",
      calls_section(calls),
      "\n\n## products\n",
      products_section(candidates),
      "\n\n## final\n",
      section(final_text(messages), @final_cap),
      "\n"
    ])
  end

  defp auxiliary_context([%{auxiliary_class: class, blocks: blocks} | _]) do
    text = Enum.map_join(blocks, "\n", &Map.get(&1, "text", ""))

    "ixway.auxiliary-digest.v1\nclass #{class}\n\n## instructions\n" <>
      clip(text, @user_cap) <> "\n"
  end

  defp auxiliary_context(_messages), do: ""

  @doc "The memo key: sha256 over the digest bytes."
  @spec hash(digest :: String.t()) :: binary()
  def hash(digest), do: :crypto.hash(:sha256, digest)

  @doc """
  Loads one tool call's content halves, ready for `build_call/1`.

  A call whose use half was never absorbed, or whose stored halves carry no
  content, is `{:error, :content_unavailable}` — the no-capture posture,
  same as `load_turn/1`. A missing result is *not* that: pending is a real
  state and digests as one.
  """
  @spec load_call(tool_call_id :: Ecto.UUID.t()) ::
          {:ok, call()} | {:error, :not_found | :content_unavailable}
  def load_call(tool_call_id) do
    row =
      Repo.one(
        from t in ToolCall,
          left_join: uc in ContentBlock,
          on: uc.hash == t.use_block_hash,
          left_join: rc in ContentBlock,
          on: rc.hash == t.result_block_hash,
          where: t.id == ^tool_call_id,
          select: %{
            tool_use_id: t.tool_use_id,
            use_hash: t.use_block_hash,
            result_hash: t.result_block_hash,
            use_content: uc.content,
            result_content: rc.content
          }
      )

    case row do
      nil ->
        {:error, :not_found}

      %{use_hash: nil} ->
        {:error, :content_unavailable}

      %{use_content: nil} ->
        {:error, :content_unavailable}

      %{result_hash: hash, result_content: nil} when not is_nil(hash) ->
        {:error, :content_unavailable}

      row ->
        {:ok, decode_call(row)}
    end
  end

  @doc """
  Builds one call's digest — pure content, same iron constraint as `build/2`:
  no row ids, and the wire `toolu_…` id never reaches the bytes either, so
  byte-identical calls share one digest and one memoized label, exactly as
  byte-identical turns do.
  """
  @spec build_call(call :: call()) :: String.t()
  def build_call(call) do
    IO.iodata_to_binary([
      @call_version,
      "\n\n## call\n",
      call.name,
      " ",
      status(call),
      "\n\n## input\n",
      clip(render_json(call.input), @call_input_cap),
      "\n\n## output\n",
      call_output(call),
      "\n"
    ])
  end

  defp call_output(%{result: nil}), do: "(pending)"
  defp call_output(%{result: result}), do: section(result, @call_output_cap)

  defp decode_call(row) do
    use_block = Jason.decode!(row.use_content)
    result = row.result_content && Jason.decode!(row.result_content)
    call_from_blocks(row.tool_use_id, use_block, result)
  end

  @doc """
  One call from its canonical use and result blocks, ready for `build_call/1`.

  The stored path decodes the blocks out of `content_blocks`; the ephemeral
  tier passes the same canonical maps from the bytes in hand. One function,
  so the two produce the same digest and share one memoized label.
  """
  @spec call_from_blocks(tool_use_id :: String.t(), use_block :: map(), result :: map() | nil) ::
          call()
  def call_from_blocks(tool_use_id, use_block, result) do
    %{
      tool_use_id: tool_use_id,
      name: use_block["name"] || "unknown",
      input: use_block["input"] || %{},
      result: result && result_text(result),
      error?: result != nil and result["is_error"] == true
    }
  end

  defp group_messages(rows) do
    rows
    |> Enum.chunk_by(& &1.seq)
    |> Enum.map(fn [%{role: role} | _rest] = chunk ->
      %{role: role, blocks: Enum.map(chunk, &Jason.decode!(&1.content))}
    end)
  end

  # -- user text ------------------------------------------------------------

  # Real user text: text blocks of `user`-role messages, minus injected
  # system reminders and harness-authored prompts. `system`-role messages
  # inside the turn are harness injections, not the human — same reasoning
  # as the turn-boundary rule.
  defp user_text(messages) do
    messages
    |> user_texts()
    |> Enum.reject(&HarnessPrompt.harness?/1)
    |> Enum.join("\n")
  end

  defp user_texts(messages) do
    for %{role: "user", blocks: blocks} <- messages,
        %{"type" => "text", "text" => text} <- blocks,
        not reminder_text?(text),
        do: text
  end

  # Absent entirely unless a harness prompt is present — see `@version`.
  defp harness_section(messages) do
    prompts =
      messages
      |> user_texts()
      |> Enum.map(&{HarnessPrompt.kind(&1), &1})
      |> Enum.reject(fn {kind, _text} -> is_nil(kind) end)

    case prompts do
      [] ->
        ""

      prompts ->
        lines =
          Enum.map_join(prompts, "\n", fn {kind, text} ->
            "- #{kind}: #{clip(single_line(text), @excerpt_cap)}"
          end)

        "\n\n## harness\n" <> lines
    end
  end

  @doc """
  Whether a text block is an injected harness marker rather than the human —
  a `<system-reminder>` or a `<local-command-caveat>`.

  The digest strips these from user text; the recurrence report
  applies the same rule when picking a turn's task key — one definition, so
  the two layers cannot disagree about what counts as the user's words.
  """
  @spec reminder_text?(text :: String.t()) :: boolean()
  def reminder_text?(text) do
    trimmed = String.trim_leading(text)
    Enum.any?(@injection_markers, &String.starts_with?(trimmed, &1))
  end

  # -- final assistant text -------------------------------------------------

  defp final_text(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value("", &assistant_text/1)
  end

  defp assistant_text(%{role: "assistant", blocks: blocks}) do
    case for %{"type" => "text", "text" => text} <- blocks, do: text do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  defp assistant_text(_message), do: nil

  # -- tool calls -----------------------------------------------------------

  # Pairs each tool_use with its tool_result by the wire's `tool_use_id` —
  # wire content, not a row id. A use with no result is a real state
  # (abandoned branch, turn in flight) and renders as pending.
  defp pair_calls(messages) do
    blocks = Enum.flat_map(messages, & &1.blocks)

    results =
      for %{"type" => "tool_result"} = block <- blocks,
          into: %{},
          do: {block["tool_use_id"], block}

    for %{"type" => "tool_use"} = use <- blocks do
      result = Map.get(results, use["id"])

      %{
        name: use["name"] || "unknown",
        input: render_json(use["input"] || %{}),
        result: result && result_text(result),
        error?: result != nil and result["is_error"] == true
      }
    end
  end

  defp result_text(%{"content" => content}) do
    case for %{"type" => "text", "text" => text} <- Blocks.lift_content(content), do: text do
      [] -> render_json(content)
      texts -> Enum.join(texts, "\n")
    end
  end

  defp result_text(_result), do: ""

  defp calls_section([]), do: "(none)"

  defp calls_section(calls) do
    dominant = dominant_indexes(calls)

    calls
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {call, index} ->
      line =
        "#{index}. #{call.name} #{status(call)} " <>
          "(in #{format_size(in_bytes(call))}, out #{format_size(out_bytes(call))})"

      if call.error? or in_bytes(call) >= @large_input_bytes or (index - 1) in dominant do
        [line, excerpt("in", call.input), excerpt("out", call.result)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n")
      else
        line
      end
    end)
  end

  # Size-dominance is the pure-content proxy for token-dominance: the top-N
  # calls by combined input+result bytes, floored so a turn of uniformly tiny
  # calls excerpts nothing.
  defp dominant_indexes(calls) do
    calls
    |> Enum.with_index()
    |> Enum.filter(fn {call, _index} ->
      in_bytes(call) + out_bytes(call) >= @dominant_floor_bytes
    end)
    |> Enum.sort_by(fn {call, _index} -> -(in_bytes(call) + out_bytes(call)) end)
    |> Enum.take(@dominant_top)
    |> MapSet.new(fn {_call, index} -> index end)
  end

  defp status(%{error?: true}), do: "ERROR"
  defp status(%{result: nil}), do: "pending"
  defp status(_call), do: "ok"

  defp in_bytes(call), do: byte_size(call.input)
  defp out_bytes(%{result: nil}), do: 0
  defp out_bytes(%{result: result}), do: byte_size(result)

  defp excerpt(_label, nil), do: nil
  defp excerpt(label, text), do: "   #{label}: #{clip(single_line(text), @excerpt_cap)}"

  defp single_line(text), do: text |> String.split("\n") |> Enum.join(" ⏎ ")

  defp format_size(bytes) when bytes < 1024, do: "#{bytes}B"
  defp format_size(bytes), do: :erlang.float_to_binary(bytes / 1024, decimals: 1) <> "KB"

  # -- detector candidates ----------------------------------------------------

  defp products_section([]), do: "(none)"

  defp products_section(candidates) do
    Enum.map_join(candidates, "\n", fn candidate ->
      IO.iodata_to_binary([
        "- ",
        Map.fetch!(candidate, :kind),
        case Map.get(candidate, :title) do
          nil -> []
          title -> [" \"", single_line(title), "\""]
        end,
        case Map.get(candidate, :refs, %{}) do
          empty when empty == %{} -> []
          refs -> [" ", render_json(refs)]
        end
      ])
    end)
  end

  # -- rendering ------------------------------------------------------------

  defp section("", _cap), do: "(none)"
  defp section(text, cap), do: clip(text, cap)

  defp clip(text, cap) do
    length = String.length(text)

    if length <= cap do
      text
    else
      String.slice(text, 0, cap) <> "…[+#{length - cap} chars]"
    end
  end

  # Key-sorted JSON: `Jason.encode!`'s map order follows Erlang map
  # iteration, which is not contractual across releases — and these bytes
  # feed the memo key.
  defp render_json(value) when is_map(value) do
    inner =
      value
      |> Enum.sort_by(fn {key, _inner} -> key end)
      |> Enum.map_join(",", fn {key, inner} -> render_json(key) <> ":" <> render_json(inner) end)

    "{" <> inner <> "}"
  end

  defp render_json(value) when is_list(value) do
    "[" <> Enum.map_join(value, ",", &render_json/1) <> "]"
  end

  defp render_json(value), do: Jason.encode!(value)
end
