defmodule Ixway.Observe.Replay do
  @moduledoc """
  Re-derives a response from the bytes `raw_captures` kept.

  Raw capture is the source of truth and every derived table is reproducible
  from it. The original buffer only ever re-derived *usage* — the content the
  model produced was parsed once, in flight, and discarded. That is enough to
  bill a request and not enough to attribute it, because the output side of
  attribution needs to know which blocks came back and how large each one was.

  This module closes that gap and is the substrate the rest of derivation is
  developed against: every later step (block hashing, the prefix graph,
  accretion, attribution, the tree) consumes what this produces, and
  `mix ixway.reingest` replays historical captures through it.

  ## Usage is the dialect's, not ours

  `usage` and `usage_json` come from `c:Ixway.Dialect.extract_usage/3` rather
  than from the assembler here. One authority means replay cannot quietly
  disagree with what the ledger recorded live — and the test suite asserts that
  equality against the real corpus, because "re-derivable by replay" is
  otherwise a claim rather than a property.

  ## One rule inherited from the hot path

  Absent usage stays `nil`. Never `0`. The unpriced-is-not-zero rule forbids
  the silent zero, and a reassembler that emitted `%{"output_tokens" => 0}`
  for a body it could not parse would price as a trusted free request.
  """

  alias Ixway.Dialect
  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Replay
  alias Ixway.Observe.Replay.{Response, Served}

  @doc """
  Reassembles a captured response body.

  Options:

    * `:stream` — whether the exchange was streamed. Defaults to sniffing the
      body, which is what re-ingesting a row whose flag was never recorded has
      to fall back on.
    * `:http_status` — lets the dialect skip usage extraction on error bodies.
    * `:usage` — a `{usage, usage_json}` pair the caller already resolved;
      when present the dialect is not asked to decode the body again.
  """
  @spec response(body :: binary() | nil, dialect_id :: atom(), opts :: keyword()) ::
          {:ok, Response.t()}
  def response(body, dialect_id, opts \\ [])

  def response(nil, _dialect_id, _opts), do: {:ok, %Response{interrupted: true}}
  def response("", _dialect_id, _opts), do: {:ok, %Response{interrupted: true}}

  # Gemini frames a stream as SSE or as one JSON array (ADR-0294); its
  # assembler reads either.
  def response(body, :gemini, opts) when is_binary(body) do
    {usage, usage_json} =
      Keyword.get_lazy(opts, :usage, fn ->
        Dialect.Gemini.extract_usage(nil, Keyword.get(opts, :http_status), body)
      end)

    %Response{} =
      assembled = Replay.Gemini.from_body(body, Keyword.get(opts, :stream, false) == true)

    {:ok, %Response{assembled | usage: usage, usage_json: usage_json}}
  end

  def response(body, dialect_id, opts) when is_binary(body) do
    streamed? = Keyword.get_lazy(opts, :stream, fn -> sse?(body) end) || false
    assemble_response(streamed?, body, dialect_id, opts)
  end

  @doc """
  Reassembles a captured streamed response from an already-parsed SSE event
  list — what `response/3` delegates through for streamed bodies. A caller
  that parsed the body once (settlement) hands the same events to
  usage extraction and to this, so one settlement runs one SSE parse.

  Options:

    * `:http_status` — lets the dialect skip usage extraction on error bodies.
    * `:usage` — a `{usage, usage_json}` pair the caller already resolved;
      when present the dialect is not consulted again.
  """
  @spec response_from_events(
          events :: [SSE.json_event()],
          dialect_id :: atom(),
          opts :: keyword()
        ) :: {:ok, Response.t()}
  def response_from_events(events, dialect_id, opts \\ []) when is_list(events) do
    {usage, usage_json} = events_usage(events, dialect_id, opts)
    %Response{} = assembled = assemble_from_events(dialect_id, events)
    {:ok, %Response{assembled | usage: usage, usage_json: usage_json}}
  end

  defp events_usage(events, dialect_id, opts) do
    case Keyword.fetch(opts, :usage) do
      {:ok, {usage, usage_json}} ->
        {usage, usage_json}

      :error ->
        Dialect.module!(dialect_id).extract_usage_from_events(
          Keyword.get(opts, :http_status),
          events
        )
    end
  end

  # A streamed body is parsed exactly once and flows through the events path;
  # the non-streamed (JSON) path is untouched.
  defp assemble_response(true, body, dialect_id, opts) do
    body
    |> SSE.parse_json()
    |> response_from_events(dialect_id, Keyword.take(opts, [:http_status, :usage]))
  end

  defp assemble_response(false, body, dialect_id, opts) do
    {usage, usage_json} =
      Keyword.get_lazy(opts, :usage, fn ->
        Dialect.module!(dialect_id).extract_usage(false, Keyword.get(opts, :http_status), body)
      end)

    %Response{} = assembled = assemble_json(dialect_id, body)
    {:ok, %Response{assembled | usage: usage, usage_json: usage_json}}
  end

  defp assemble_from_events(:anthropic, events), do: Replay.Anthropic.from_events(events)
  defp assemble_from_events(:responses, events), do: Replay.Responses.from_events(events)
  defp assemble_from_events(:openai_chat, events), do: Replay.OpenAIChat.from_events(events)
  defp assemble_from_events(:gemini, events), do: Replay.Gemini.from_events(events)

  # `:openai_chat` had no assembler until ADR-0113: a `tool_use` block
  # published from a response had no matching identity in the history that
  # replayed it (ADR-0094's integration boundary). It has one now —
  # `Ixway.Chat.Canonical.tool_use_block/1` builds both sides.
  #
  # Completions carry a pre-templated prompt and no message structure, and
  # an embeddings body is vectors (ADR-0293), so neither assembles blocks:
  # their walk stays empty, exactly as before. They still name what served
  # them, which is all these read (ADR-0295).
  defp assemble_from_events(_dialect_id, events),
    do: Served.from_events(%Response{streamed: true}, events)

  defp assemble_json(:anthropic, body), do: Replay.Anthropic.from_json(body)
  defp assemble_json(:responses, body), do: Replay.Responses.from_json(body)
  defp assemble_json(:openai_chat, body), do: Replay.OpenAIChat.from_json(body)

  defp assemble_json(dialect_id, body)
       when dialect_id in [:openai_completions, :openai_embeddings] do
    case Jason.decode(body) do
      {:ok, %{} = object} -> Served.put(%Response{streamed: false}, object)
      _ -> %Response{streamed: false}
    end
  end

  defp assemble_json(_dialect_id, _body), do: %Response{streamed: false}

  defp sse?(body), do: String.contains?(body, "data:")
end
