defmodule Ixway.Observe.Classify do
  @moduledoc """
  What kind of request this is: `ixway_extraction`, `subagent`, `compaction`,
  `utility`, or `main`.

  Precedence is load-bearing and runs
  `ixway_extraction > subagent > compaction > utility > main`, because the
  classes overlap — a subagent one-shot is a subagent, and a compaction that
  also swapped its toolset is a compaction. The extraction class sits above
  everything: whatever rides a key the operator flagged `role: extraction` is
  extraction traffic, and any weaker reading reopens the feedback loop
  (ADR-0030).

  ## Why this exists at all

  Harness one-shots wreck attribution if charged naively. A per-Bash security
  monitor re-sends a large persona around a sliding window and never
  prefix-chains, so in one measured session **26 monitor calls claimed 920k
  of 1.2M tokens for 36k of unique content**. Classification is
  what lets those calls be excluded from the conversation thread and their
  repeated blocks attributed zero.

  ## The signals, strongest first

  The reference implementation classified almost entirely by matching English
  prefixes against system-prompt text, which is its most fragile heuristic.
  Every signal below that ranks above `:phrase` was found by measuring the
  corpus, and each is robust to the wording changing:

  * **`:key_role`** — the virtual key was minted `role: extraction`
    (ADR-0030's loop rule). Operator-configured, body-independent — it holds
    on a no-capture deployment — and never prompt text. Exact.
  * **`:asserted_agent`** — the harness sent an agent id (`x-ixway-agent-id`,
    or Claude Code's `x-claude-code-agent-id`). Exact, and the one signal a
    custom harness can produce with a single header; `Ixway.Observe.Agents`
    holds what it takes to nest that actor under its parent (ADR-0113).
  * **`:path`** — a `count_tokens` request is a probe by virtue of its
    endpoint. Exact.
  * **`:structural`** — the output cap, tool count, structured-output shape
    and whether the history holds an earlier reply. A request capped at 64
    output tokens with no tools is not a conversation turn, and a
    `json_schema` output format (Anthropic `output_config.format`, Responses
    `text.format`, Chat `response_format`, Gemini `generationConfig`'s
    `responseSchema` or `responseJsonSchema`) means the caller wanted one
    structured value back when the request carries no tools (with tools it
    is an agent step that must end in a schema). A tool-less, uncapped request is a probe unless
    its history already carries an assistant reply, which makes it a plain
    chat client's later turn. A Responses request naming a
    `previous_response_id` carries one by reference: the provider stores the
    history it continues. None of it depends on prose. Chat's
    `max_completion_tokens` and Responses' `max_output_tokens` are the same
    cap as `max_tokens`.
  * **`:phrase`** — configurable text matching, the fallback of last resort.

  ## Every signal is read off the projected body, never the raw wire

  `:structural` and `:phrase` both name `tools`, `system`, `messages` and
  `max_tokens`. A Responses body (Codex CLI) states not one of them
  (ADR-0025), so reading it raw filed the entire dialect as a tool-free,
  uncapped `{:utility, :probe}` — see `classify/2`'s first clause and
  ADR-0075. Bodies in another vocabulary are projected onto this one first,
  by the *same* function `Ixway.Observe.Blocks.walk/1` and
  `Ixway.Observe.Accretion.thread_messages/1` use. Adding a fourth dialect
  means adding a clause there, not a signal here.

  ## The phrase table is configuration, not constants

  It lives in application config precisely because it *will* break: it is
  matching English written by another vendor's product team. Ship a default,
  let an operator override it, and make the classifier degrade to a weaker
  method rather than to a wrong answer.

  ## What the corpus cannot tell us

  Redaction destroys prose by design, so **no phrase matches on the reference
  corpus** and its compaction request classifies `:main`. That is recorded in
  the tests as a fixture artifact rather than papered over: asserting
  `:compaction` there would be asserting a fiction, and inventing a structural
  compaction detector the corpus cannot validate would be worse. The mechanism
  is tested by injecting a phrase; the corpus is tested for what it actually
  shows.

  Note also that the corpus's compaction request shares `system[0]` with the
  main loop — cohort `8ee36213` covers exchanges 3, 6, 7, 14, 15 **and** 16 —
  which falsifies the billing-header cohort as a way to *label* compaction,
  however well it separates the other personas.
  """

  alias Ixway.Chat.Canonical
  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Responses
  alias Ixway.Observe.BoundedString
  alias Ixway.Operator.Settings

  @type class ::
          :ixway_extraction
          | :ixway_classification
          | :ixway_ask
          | :ixway_routing
          | :ixway_qualification
          | :subagent
          | :compaction
          | :utility
          | :main

  # Every class a request can settle with, as stored. The filter vocabulary
  # (`Ixway.Query.Model`) reads this list rather than restating it, so a class
  # added here gets its chip without a UI change.
  @classes ~w(main subagent compaction utility ixway_extraction ixway_classification ixway_ask
               ixway_routing ixway_qualification)
  @type subclass :: :probe | :one_shot | :structured | :embedding | nil
  @type method ::
          :internal_service
          | :key_role
          | :asserted_agent
          | :path
          | :phrase
          | :structural
          | :default
  @type confidence :: :exact | :high | :medium | :low

  @type verdict :: %{
          class: class(),
          subclass: subclass(),
          method: method(),
          confidence: confidence(),
          in_thread?: boolean()
        }

  # A conversation turn is not capped this low. Measured: the corpus's
  # one-shots cap at 64 and its probes at 1, against 64,000 for real work.
  @one_shot_max_tokens 1024

  @default_phrases [
    compaction: ["Your task is to create a detailed summary"]
  ]

  @doc "Every storable request class, as the ledger spells it."
  @spec classes() :: [String.t()]
  def classes, do: @classes

  @doc """
  Classifies one request.

  `context` carries what the walk cannot see: `:key_role` from the ETS-warmed
  virtual key, `:agent_id` as asserted by the harness, and `:path` as
  received.

  A `nil` body is the no-capture and undecodable case, not an error: the
  context signals still apply, and everything structural degrades to the
  default rather than failing. The key role in particular must survive a
  missing body — the extraction loop terminates whether or not capture is on.
  """
  @spec classify(body :: map() | nil, context :: map()) :: verdict()
  def classify(body, context \\ %{})

  # A Responses body states none of `tools`, `system` or `messages` at the top
  # level (ADR-0025), so read raw it classifies as a zero-tool, uncapped
  # `{:utility, :probe}` — which takes the whole dialect out of threading,
  # accretion and turn extraction (ADR-0075). It is projected first instead.
  #
  # The guard is `Blocks.walk/1`'s, verbatim: three readers of "is this a
  # projection" that can disagree is a foreign-key failure waiting to happen.
  def classify(%{"input" => input} = body, context) when is_list(input) or is_binary(input) do
    body |> project_responses() |> classify(context)
  end

  # A Gemini body (ADR-0294), through the projection the block walker reads.
  # Its output cap rides in `generationConfig`, which the projection names
  # `max_tokens`, so a one-token probe is still a probe.
  #
  # The projection carries no response schema (translation has no use for
  # one), so a schema in `generationConfig` is restated here in Anthropic's
  # spelling, which `structured_output?/1` already reads.
  def classify(%{"contents" => contents} = body, context) when is_list(contents) do
    body
    |> Gemini.project(nil)
    |> put_gemini_schema(gemini_response_schema?(body))
    |> classify(context)
  end

  def classify(body, context) when is_map(body) do
    # The canonical vocabulary, for the reason `Blocks.walk/1` states: the
    # signals below name `tools`, `system`, `messages` and `max_tokens`, and a
    # Chat Completions body spells a tool round trip differently. The identity
    # on an Anthropic body, so no guard (ADR-0113).
    body = Canonical.body(body)

    case key_role_class(context) do
      nil ->
        cond do
          asserted_agent?(context) -> verdict(:subagent, nil, :asserted_agent, :exact)
          count_tokens?(context) -> verdict(:utility, :probe, :path, :exact)
          compaction?(body) -> verdict(:compaction, nil, :phrase, :high)
          true -> structural(body)
        end

      class ->
        verdict(class, nil, :key_role, :exact)
    end
  end

  def classify(_body, context) do
    case key_role_class(context) do
      nil -> verdict(:main, nil, :default, :low)
      class -> verdict(class, nil, :key_role, :exact)
    end
  end

  @doc """
  Classifies an `/v1/embeddings` request (ADR-0293), which is known by its
  route rather than its body: `{:utility, :embedding}`, never in a thread.

  Its `input` is text to embed, and it shares the key a Responses body states
  its conversation under, so `classify/2` would project it into turns. An
  asserted agent does not make it a subagent call either. A role-flagged key
  keeps its own class, so ixway's own traffic is still recognised.
  """
  @spec embeddings(context :: map()) :: verdict()
  def embeddings(context) do
    case key_role_class(context) do
      nil -> verdict(:utility, :embedding, :path, :exact)
      class -> verdict(class, nil, :key_role, :exact)
    end
  end

  @doc """
  Whether a class belongs in the reconstructed conversation.

  Utility one-shots and probes are excluded: they are billed, and they appear
  in spend, but threading them would show a per-Bash monitor's transcript-sized
  persona as a fake conversation turn. Compaction is excluded from the thread
  for a different reason — it *replaces* the thread rather than continuing it —
  but it still needs a home in the tree, so exclusion here must never mean
  disappearance downstream. Extraction traffic is excluded for a third:
  accretion is gated on this flag, so extraction requests never mint turns —
  the structural half of ADR-0030's loop rule (the eligibility query is the
  other half).
  """
  @spec in_thread?(class :: class()) :: boolean()
  def in_thread?(class), do: class in [:main, :subagent]

  @doc "The configured phrase table, overridable per deployment."
  @spec phrases(kind :: atom()) :: [String.t()]
  def phrases(kind) do
    case Settings.value!("classify.phrases") do
      overrides when map_size(overrides) > 0 -> Map.get(overrides, to_string(kind), [])
      _compiled_default -> Keyword.get(@default_phrases, kind, [])
    end
  end

  # Projects a Responses body onto the vocabulary every signal below is
  # written in. `Responses.block_sections/1` and not `parse_request/1`, which
  # joins the developer messages into one system string and would hand
  # `phrase/1` a different haystack than the block walker sees.
  #
  # `max_output_tokens` feeds the one-shot and probe rules: Responses renamed
  # the output cap, it did not change what a cap of 1 means about the caller's
  # intent, and leaving it unmapped would thread a genuine probe as `:main`.
  # Read only when `max_tokens` is absent, which in this dialect is always.
  #
  # Tools are the union of flattened `additional_tools` and any top-level
  # `tools`, matching `parse_request/1`: the question here is how many tools
  # the request has, not which of them the block walker hashes.
  defp project_responses(body) do
    sections = Responses.block_sections(body)

    body
    |> Map.drop(["input", "max_output_tokens"])
    |> Map.merge(sections)
    |> Map.put("tools", sections["tools"] ++ List.wrap(body["tools"]))
    |> Map.put_new_lazy("max_tokens", fn -> body["max_output_tokens"] end)
  end

  defp structural(body) do
    tools = body |> Map.get("tools") |> List.wrap() |> length()
    max_tokens = output_cap(body)

    cond do
      # A single output token buys a yes/no, not a turn.
      max_tokens == 1 ->
        verdict(:utility, :probe, :structural, :high)

      # Anything else with tools is an agent step, schema or not: an agent
      # loop that must end in a structured value (Codex `--output-schema`, an
      # Agents SDK `output_type`) attaches the schema to every step beside its
      # tools, and those steps are the conversation, in every dialect alike.
      tools > 0 ->
        verdict(:main, nil, :default, :medium)

      # The caller wanted exactly one structured value back.
      structured_output?(body) ->
        verdict(:utility, :structured, :structural, :high)

      is_integer(max_tokens) and max_tokens <= @one_shot_max_tokens ->
        verdict(:utility, :one_shot, :structural, :high)

      is_nil(max_tokens) ->
        uncapped_without_tools(body)

      true ->
        verdict(:main, nil, :default, :medium)
    end
  end

  # No tools and no cap, but the history carries a reply the model already
  # gave: a plain chat client's later turn, not a probe.
  defp uncapped_without_tools(body) do
    if replied_before?(body),
      do: verdict(:main, nil, :structural, :medium),
      # No tools, no cap and no earlier reply: a bare probe rather than a turn.
      else: verdict(:utility, :probe, :structural, :medium)
  end

  # Chat Completions renamed the output cap too. When a client sends
  # both, `max_completion_tokens` wins, as in `Ixway.Dialect.OpenAIChat`'s
  # own parse.
  defp output_cap(body), do: body["max_completion_tokens"] || body["max_tokens"]

  # Each dialect's spelling of "answer with one value matching this schema":
  # Anthropic's `output_config.format`, Responses' `text.format` and Chat
  # Completions' `response_format`. Gemini's arrives here restated as
  # Anthropic's, by `put_gemini_schema/2`. `json_object` is not a schema, and
  # a JSON-mode chat turn is still a turn.
  @structured_output_paths [
    ["output_config", "format", "type"],
    ["text", "format", "type"],
    ["response_format", "type"]
  ]

  defp structured_output?(body) do
    Enum.any?(@structured_output_paths, &(dig(body, &1) == "json_schema"))
  end

  # Gemini's spellings of "answer with one value matching this schema":
  # `responseSchema` (its OpenAPI subset) and `responseJsonSchema` (JSON
  # Schema), each also in snake case. Either needs a `responseMimeType` of
  # `application/json` or `text/x.enum`, which the API enforces, so the
  # schema alone decides. A bare `application/json` MIME type is JSON mode,
  # not a schema, as `json_object` is in Chat.
  @gemini_schema_keys ~w(responseSchema responseJsonSchema _responseJsonSchema
                         response_schema response_json_schema)

  defp gemini_response_schema?(body) do
    config = body["generationConfig"] || body["generation_config"]

    is_map(config) and
      Enum.any?(@gemini_schema_keys, &match?(%{} = schema when map_size(schema) > 0, config[&1]))
  end

  defp put_gemini_schema(projected, false), do: projected

  defp put_gemini_schema(projected, true),
    do: Map.put(projected, "output_config", %{"format" => %{"type" => "json_schema"}})

  # `get_in/2` raises on a string where a map was expected, and a malformed
  # body must degrade, not crash settlement.
  defp dig(value, []), do: value
  defp dig(%{} = map, [key | rest]), do: dig(Map.get(map, key), rest)
  defp dig(_value, _path), do: nil

  # An assistant message before the last one: the model has answered in this
  # conversation already. The last message is excluded so a prefill — an
  # assistant message that starts the reply being asked for — does not count.
  #
  # A Responses continuation (`previous_response_id`) has answered
  # already too: its history, the earlier reply included, is stored by the
  # provider rather than resent, so the body never shows an assistant
  # message. It is the same later turn a replaying client sends. Read with
  # settlement's bound, so a request classed this way is one the prefix graph
  # can link. A housekeeping call (a title, a summary) that names the
  # conversation's last response reads the same way and joins the thread;
  # nothing in the body tells the two apart.
  defp replied_before?(%{"previous_response_id" => id}) when is_binary(id),
    do: BoundedString.bound_or_nil(id) != nil

  defp replied_before?(body) do
    body
    |> Map.get("messages")
    |> List.wrap()
    |> Enum.drop(-1)
    |> Enum.any?(&match?(%{"role" => "assistant"}, &1))
  end

  # Exactly "extraction", never a bare "any role present": future roles get
  # their own classes when their call sites arrive (ADR-0030), and an unknown
  # role silently reading as extraction would misfile whatever it marks.
  # One class per key role, ADR-0030's mechanism verbatim: "new purposes get
  # new role values, not new detection heuristics." The classification
  # ladder's escalations ride `role: classification` keys.
  defp key_role_class(context) do
    case context[:key_role] do
      "extraction" -> :ixway_extraction
      "classification" -> :ixway_classification
      "ask" -> :ixway_ask
      # ADR-0089: the classifier strategy's judge call, which rides the
      # gateway's own front door so its spend is visible and nets before any
      # saving is computed (ADR-0081 decision 9).
      "routing" -> :ixway_routing
      role when role in ["qualification", "intelligence_check"] -> :ixway_qualification
      _other -> nil
    end
  end

  defp asserted_agent?(context) do
    is_binary(context[:agent_id]) and context[:agent_id] != ""
  end

  defp count_tokens?(context) do
    is_binary(context[:path]) and
      String.contains?(context[:path], ["count_tokens", ":countTokens", "%3AcountTokens"])
  end

  # Matched across the system blocks and the first and last user messages: the
  # reference implementation found the marker in all three positions depending
  # on the client build.
  defp compaction?(body) do
    case phrases(:compaction) do
      [] -> false
      phrases -> body |> searchable_text() |> contains_any?(phrases)
    end
  end

  defp contains_any?(text, phrases), do: Enum.any?(phrases, &String.contains?(text, &1))

  defp searchable_text(body) do
    # A reference carries no text of its own, so it must not stand where a
    # compaction prompt would be the first or last message.
    messages =
      body |> Map.get("messages") |> List.wrap() |> Enum.reject(&item_reference?/1)

    [
      body |> Map.get("system") |> text_of(),
      messages |> List.first() |> text_of(),
      messages |> List.last() |> text_of()
    ]
    |> Enum.join("\n")
  end

  # As `Responses.block_sections/1` projects one, whatever its spelling.
  defp item_reference?(%{"role" => "assistant", "content" => [%{"type" => "item_reference"}]}),
    do: true

  defp item_reference?(_message), do: false

  defp text_of(nil), do: ""
  defp text_of(value) when is_binary(value), do: value
  defp text_of(value) when is_list(value), do: Enum.map_join(value, "\n", &text_of/1)

  defp text_of(%{"content" => content}), do: text_of(content)
  defp text_of(%{"text" => text}) when is_binary(text), do: text
  defp text_of(_value), do: ""

  defp verdict(class, subclass, method, confidence) do
    %{
      class: class,
      subclass: subclass,
      method: method,
      confidence: confidence,
      in_thread?: in_thread?(class)
    }
  end
end
