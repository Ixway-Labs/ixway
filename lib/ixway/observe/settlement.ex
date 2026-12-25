defmodule Ixway.Observe.Settlement do
  alias Ixway.Billing.Captured
  alias Ixway.Economics.{Tariff, Tariffs}

  @moduledoc """
  Everything about persisting a settled request that does **not** need the
  chain — usage extraction, pricing, the counterfactual, and the ledger row's
  non-chain fields.

  This is the half of ingest that parallelizes. The tamper-evident hash chain
  forces a single writer per `chain_id`, but only the chain stamp and the
  insert genuinely need to be serialized; parsing an SSE body, resolving a
  price, and computing a counterfactual are per-request work that a single
  process had been doing only because it happened to live there.

  Splitting them is what lets `Ixway.Observe.Pipeline` run processors
  concurrently and pin just the batcher to one. `Ixway.Observe.Writer` takes
  what this produces and stamps it.

  Extracted verbatim from the original `Observe.Buffer` — the parity suite
  asserts the ledger row is byte-identical to what that wrote.
  """

  alias Ixway.Dialect.{Gemini, Responses, SSE}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Backend, CaptureContext, Key, Registry, RoutingDecision}
  alias Ixway.JSON.Object
  alias Ixway.Observe.{Blocks, BoundedString, Classify, Envelope, MCPDeclarations, Replay}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Observe.Extract.Ephemeral
  alias Ixway.Observe.Routing.Handoff
  alias Ixway.Observe.Settlement.Served
  alias Ixway.Pricing

  alias Ixway.Pricing.{
    BaselineBasis,
    Basis,
    BilledMode,
    CatalogRates,
    OnPrem,
    Table,
    UndeclaredPrice
  }

  alias Ixway.Routing.Intelligence.Billing, as: JudgmentBilling
  alias Ixway.Security.{BodyCredentials, Credentials}

  @enforce_keys [:envelope, :usage, :costing, :fields]
  defstruct [
    :envelope,
    :usage,
    :usage_json,
    :costing,
    :counterfactual,
    :fields,
    :ephemeral_turn,
    :routing_handoff,
    :message_count,
    blocks: [],
    response_blocks: [],
    mcp_servers: []
  ]

  @type t :: %__MODULE__{
          envelope: Envelope.t(),
          usage: Pricing.usage() | nil,
          usage_json: map() | nil,
          costing: map(),
          counterfactual: map() | nil,
          fields: map(),
          blocks: [Ixway.Observe.Block.t()],
          message_count: non_neg_integer() | nil,
          response_blocks: [Ixway.Observe.Block.t()],
          ephemeral_turn: Ephemeral.turn() | nil,
          routing_handoff: Handoff.offer() | nil,
          mcp_servers: [MCPDeclarations.t()]
        }

  @doc """
  Prepares a settled envelope for the writer.

  Raises on a malformed envelope rather than swallowing it — the pipeline's
  failure handler is what makes one bad envelope a single loud lost row
  instead of a dead ingest path.
  """
  @spec prepare(envelope :: Envelope.t()) :: t()
  def prepare(%Envelope{} = envelope) do
    dialect = Ixway.Dialect.module!(envelope.ingress_dialect)

    # Redacted once, here, before anything reads the bytes. **Settlement must
    # hash the bytes the capture will store** (ADR-0076) — hashing the wire
    # body while storing a redacted one gives a block two identities, and the
    # `message_blocks -> content_blocks` foreign key then refuses the row
    # `Accretion` writes from the capture, stopping a session accreting for
    # good. It cannot reproduce under `mix ixway.reingest`, which walks the
    # capture on both sides and so agrees with itself.
    #
    # The envelope is rebound rather than carried beside a second copy of the
    # same bytes: two names for one body is how the two drift apart again.
    # From here on `request_body` and `response_body` are the protected
    # bodies, and they are what the writer stores verbatim.
    {envelope, secrets} = protect_credentials(envelope)

    # Decoded once and shared: the walk, the classifier and the billed-mode
    # read each used to run their own full Jason.decode of the same
    # multi-hundred-KB body — pure duplicate CPU in the processors whose
    # throughput bounds the pipeline's drain rate.
    decoded_request = decode_request(envelope)

    # Credentials the body carries for a third party (an MCP server's token)
    # are part of the same one redaction, found at the dialect's declared
    # fields of the decoded body. A request without one pays nothing more;
    # one with one is decoded a second time, from the bytes it will store.
    {envelope, decoded_request, secrets} =
      protect_body_credentials(envelope, decoded_request, secrets)

    # Parsed once and shared, like the request body below: usage extraction,
    # replay assembly, and the response block walk all consume this one event
    # list. Each used to run its own full SSE split plus a Jason.decode per
    # event over the same multi-MB body — three passes per streamed
    # passthrough settlement, two per translated one.
    response_events = parse_response_events(envelope)
    outcome = response_outcome_fields(envelope, response_events)

    outcome =
      if envelope.status in [:ok, :upstream_error],
        do: outcome,
        else: Map.delete(outcome, :status)

    envelope = apply_response_outcome(envelope, outcome)

    {usage, usage_json} = resolve_usage(envelope, dialect, response_events)
    usage = financial_usage(envelope, usage)

    costing = cost_for(envelope, usage, {usage_json, decoded_request, response_events})

    actual_for_saving = saving_actual(costing)

    counterfactual =
      Captured.compute(envelope, usage, actual_for_saving) ||
        BaselineBasis.compute(envelope, usage, actual_for_saving)

    # Walked here, in a Broadway processor, rather than in the deriver: the
    # bytes are in hand whether or not policy lets us keep them, and
    # writing the block columns with the ledger row is what keeps the prefix
    # candidate scan independent of derivation order. Measured at 2.3ms for
    # the largest request in the reference corpus — 326 KB, 105 blocks.
    #
    # The message count rides beside it for accretion, which reads a
    # request's new messages from these blocks and must know about a message
    # that had none (ADR-0146).
    {blocks, message_count} = walk_blocks(decoded_request, envelope)

    # Same reason as the walk: classification reads the body, and a deployment
    # with capture off would otherwise misclassify every main-loop request as
    # a probe — the structural signals all live in bytes we are not keeping.
    verdict = classify(decoded_request, envelope)
    counterfactual = Captured.qualify(counterfactual, envelope, verdict)

    # The ephemeral retention tier (ADR-0031, ADR-0072). Built here and
    # nowhere else, because here is the only place the bytes exist without
    # Postgres — the deriver reads its digest out of `content_blocks`, which
    # in the deployment this tier is for holds nothing.
    #
    # The digest rides this struct as far as the writer and is written
    # nowhere: a persisted digest is time-boxed content retention with a
    # smaller unit, which is the trade this tier exists to refuse.
    # What came back, assembled from the relayed bytes. Hashes identically to
    # the replayed copy the next request will carry, so the two are one row.
    {response_blocks, response} = walk_response(envelope, response_events, {usage, usage_json})

    # ADR-0280: private traffic is never labeled, so nothing is offered.
    ephemeral_turn =
      unless Key.private?(envelope.key) or embeddings?(envelope) do
        Ephemeral.offer(decoded_request, verdict,
          capture_provenance: get_in(envelope.session || %{}, [:provenance]),
          input_blocks: blocks,
          response_blocks: response_blocks,
          completed?: envelope.status == :ok and envelope.interrupted != true
        )
      end

    fields =
      envelope
      |> base_fields()
      |> Map.merge(outcome)
      |> Map.merge(usage_fields(usage, usage_json))
      |> Map.merge(cost_fields(costing))
      |> Map.merge(counterfactual_fields(counterfactual))
      |> Map.merge(Store.request_fields(blocks))
      |> Map.put(:total_input_tokens, Pricing.total_input(usage))
      |> Map.merge(class_fields(verdict))
      |> Map.merge(Served.fields(envelope, response))
      |> Map.put(
        :previous_response_id,
        previous_response_id(decoded_request, envelope.ingress_dialect)
      )
      |> Map.put(:item_reference_id, item_reference_id(decoded_request, envelope.ingress_dialect))
      |> protect_error(secrets)

    # ADR-0283: what a deferred routing judge reads, projected from these
    # bytes for the same reason as the ephemeral turn above. Held in memory
    # by the writer once the row exists, and written nowhere.
    routing_handoff =
      Handoff.offer(envelope.routing_decision, envelope.key, decoded_request, %{
        request_body: envelope.request_body,
        response_body: envelope.response_body,
        blocks: blocks,
        fields: fields
      })

    # ADR-0296: the remote MCP servers the request declared to its provider,
    # read from the protected body (each credential already a marker) as
    # origin, transport and auth mode. Beside the ledger row, never in it:
    # the chain hashes `fields`, and a declaration is configuration, not
    # billing. Recorded for private traffic too — an origin is no prompt text.
    mcp_servers =
      if MCPDeclarations.declared?(envelope.egress_path),
        do: MCPDeclarations.from_request(decoded_request, envelope.ingress_dialect),
        else: []

    %__MODULE__{
      envelope: envelope,
      usage: usage,
      usage_json: usage_json,
      costing: costing,
      counterfactual: counterfactual,
      fields: fields,
      blocks: blocks,
      message_count: message_count,
      response_blocks: response_blocks,
      ephemeral_turn: ephemeral_turn,
      routing_handoff: routing_handoff,
      mcp_servers: mcp_servers
    }
  end

  defp protect_credentials(%Envelope{auth_mode: :claude_subscription_relay} = envelope),
    do: {envelope, []}

  defp protect_credentials(%Envelope{} = envelope) do
    secrets = Credentials.all_secret_values(envelope.request_headers || [])
    {protect_bodies(envelope, secrets), secrets}
  end

  defp protect_bodies(envelope, secrets) do
    %{
      envelope
      | request_body: protect_body(envelope.request_body, secrets),
        response_body: protect_body(envelope.response_body, secrets)
    }
  end

  @doc """
  Ingest-dedup key over capture-intrinsic values only: client-asserted
  identity or nothing — derived identity must not feed the hash, or the same
  envelope keys differently across pipeline versions and re-ingest duplicates
  rows.
  """
  @spec idempotency_key(envelope :: Envelope.t()) :: binary()
  def idempotency_key(%Envelope{} = envelope) do
    session = envelope.session || %{}
    asserted_session = if session[:source] == "client_header", do: session[:id]

    :crypto.hash(:sha256, [
      asserted_session || "",
      "|",
      session[:agent_id] || "",
      "|",
      envelope.request_body || "",
      "|",
      envelope.response_body || "",
      "|",
      DateTime.to_iso8601(envelope.requested_at)
    ])
  end

  # A body we cannot decode yields no blocks rather than failing the request's
  # ledger row. Attribution for that request is then simply absent, which is
  # the honest outcome and is distinguishable from a request with zero blocks.
  defp decode_request(%Envelope{request_body: body}) when is_binary(body) do
    case Object.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _undecodable -> nil
    end
  end

  defp decode_request(%Envelope{}), do: nil

  # An embeddings body's `input` is text to embed, not a conversation, and it
  # shares its key with the Responses `input` the walk projects into turns.
  # Walked, every indexed chunk would mint content blocks, prefix roots and —
  # under auxiliary analysis — labeled turns (ADR-0293). Its bytes are still
  # redacted above and captured under the same policy as any other body.
  defp walk_blocks(_decoded, %Envelope{ingress_dialect: :openai_embeddings}), do: {[], nil}
  defp walk_blocks(nil, _envelope), do: {[], nil}
  defp walk_blocks(decoded, _envelope), do: Blocks.walk_counted(decoded)

  defp embeddings?(%Envelope{ingress_dialect: dialect}), do: dialect == :openai_embeddings

  # Only a genuinely streamed capture parses as SSE here. `stream: nil` — a
  # hand-built envelope, or a capture predating the flag — keeps the
  # byte-taking fallbacks below, whose sniffing rules stay their own. Parsing
  # is unconditional on `http_status` because assembly wants the events even
  # when extraction will refuse an error body its usage.
  # A Gemini stream asked for without `alt=sse` is one JSON array, which is
  # not SSE; the byte-taking readers frame it (ADR-0294).
  defp parse_response_events(%Envelope{
         ingress_dialect: :gemini,
         stream: true,
         response_body: body
       })
       when is_binary(body) and body != "" do
    if Gemini.framing(body) == :sse, do: SSE.parse_json(body)
  end

  defp parse_response_events(%Envelope{stream: true, response_body: body})
       when is_binary(body) and body != "" do
    SSE.parse_json(body)
  end

  defp parse_response_events(%Envelope{}), do: nil

  # A provider may commit HTTP 200 and later terminate the application-level
  # stream with an error event. The gateway marks that outcome without parsing
  # JSON on the request path; settlement already owns the one SSE/JSON parse,
  # so it preserves the provider's structured error here.
  defp response_outcome_fields(
         %Envelope{} = envelope,
         events
       )
       when is_list(events) do
    case Enum.find_value(events, &stream_error(&1, envelope.ingress_dialect)) do
      nil ->
        %{}

      error ->
        error =
          error
          |> maybe_put_error_request_id(upstream_error_request_id(envelope))
          |> maybe_put_error_provider(upstream_error_provider(envelope))

        %{status: "upstream_error", error: error}
    end
  end

  defp response_outcome_fields(
         %Envelope{ingress_dialect: :responses, stream: false, response_body: body} = envelope,
         _events
       )
       when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"status" => "failed", "error" => %{} = error}} ->
        %{
          status: "upstream_error",
          error:
            error
            |> Map.put("source", "upstream_json")
            |> maybe_put_error_provider(upstream_error_provider(envelope))
        }

      _ ->
        %{}
    end
  end

  defp response_outcome_fields(
         %Envelope{ingress_dialect: :openai_chat, stream: false, response_body: body} = envelope,
         _events
       )
       when is_binary(body) do
    with "minimax" <- upstream_error_provider(envelope),
         {:ok, %{"base_resp" => %{"status_code" => code} = error}}
         when is_integer(code) and code != 0 <- Jason.decode(body) do
      %{
        status: "upstream_error",
        error: %{
          "source" => "upstream_json",
          "provider" => "minimax",
          "code" => code,
          "message" => error["status_msg"]
        }
      }
    else
      _ -> %{}
    end
  end

  defp response_outcome_fields(%Envelope{}, _events), do: %{}

  defp apply_response_outcome(%Envelope{status: status} = envelope, %{
         status: "upstream_error",
         error: error
       })
       when status in [:ok, :upstream_error],
       do: %{envelope | status: :upstream_error, error: error}

  defp apply_response_outcome(envelope, _outcome), do: envelope

  defp stream_error(event, :anthropic), do: anthropic_stream_error(event)

  defp stream_error(
         %{json: %{"type" => "response.failed", "response" => %{"error" => %{} = error}}},
         :responses
       ),
       do: error |> Map.put("event", "response.failed") |> Map.put("source", "upstream_sse")

  defp stream_error(%{json: %{"type" => "error", "error" => %{} = error}}, :responses),
    do: error |> Map.put("event", "error") |> Map.put("source", "upstream_sse")

  defp stream_error(%{json: %{"type" => "error"} = payload}, :responses),
    do: payload |> Map.put("event", "error") |> Map.put("source", "upstream_sse")

  defp stream_error(%{json: %{"error" => %{} = error}}, dialect)
       when dialect in [:openai_chat, :openai_completions],
       do: error |> Map.put("event", "error") |> Map.put("source", "upstream_sse")

  defp stream_error(%{json: %{"error" => %{} = error}}, :gemini),
    do: error |> Map.put("event", "error") |> Map.put("source", "upstream_sse")

  defp stream_error(_event, _dialect), do: nil

  defp protect_error(fields, secrets) do
    Map.update(fields, :error, nil, &Credentials.redact_term(&1, secrets))
  end

  # `forwarded_body` is redacted here too, though the writer protects its
  # header credentials: it is the client's body shaped, so it states the same
  # fields, and only settlement has found them.
  defp protect_body_credentials(%Envelope{} = envelope, decoded, secrets) do
    case BodyCredentials.find(envelope.ingress_dialect, decoded) do
      [] ->
        {envelope, decoded, secrets}

      found ->
        envelope = %Envelope{
          envelope
          | request_body: BodyCredentials.redact(envelope.request_body, found),
            response_body: BodyCredentials.redact(envelope.response_body, found),
            shape: protect_forwarded(envelope.shape, found)
        }

        {envelope, decode_request(envelope), secrets ++ BodyCredentials.secrets(found)}
    end
  end

  defp protect_forwarded(%{forwarded_body: body} = shape, found) when is_binary(body),
    do: %{shape | forwarded_body: BodyCredentials.redact(body, found)}

  defp protect_forwarded(shape, _found), do: shape

  # Nil stays nil: a body we never had is not an empty one, and the capture
  # writes NULL for it either way.
  defp protect_body(nil, _secrets), do: nil

  defp protect_body(body, secrets) when is_binary(body),
    do: Credentials.redact_text(body, secrets)

  defp anthropic_stream_error(%{
         event: "error",
         json: %{"error" => %{} = error} = payload
       }) do
    error
    |> Map.put("event", "error")
    |> Map.put("source", "upstream_sse")
    |> maybe_put_error_request_id(payload["request_id"])
  end

  defp anthropic_stream_error(_event), do: nil

  defp maybe_put_error_request_id(error, request_id) when is_binary(request_id),
    do: Map.put_new(error, "request_id", request_id)

  defp maybe_put_error_request_id(error, _request_id), do: error

  defp maybe_put_error_provider(error, provider) when is_binary(provider),
    do: Map.put_new(error, "provider", provider)

  defp maybe_put_error_provider(error, _provider), do: error

  defp upstream_error_request_id(%Envelope{request_ids: %{upstream: request_id}}),
    do: request_id

  defp upstream_error_request_id(%Envelope{}), do: nil

  defp upstream_error_provider(%Envelope{
         backend_id: backend_id,
         routing_decision: %{candidate_states: states}
       })
       when is_binary(backend_id) and is_list(states) do
    Enum.find_value(states, fn
      %{"backend" => ^backend_id, "provider" => provider} -> provider
      _state -> nil
    end)
  end

  defp upstream_error_provider(%Envelope{}), do: nil

  # Absent or unparseable bytes yield no output blocks, which is the honest
  # outcome rather than an error: `output_tokens` is still billed and still
  # recorded, there is simply no block-level breakdown of it.
  #
  # The assembled response rides back beside the blocks: it also carries what
  # the bytes say served them, which `Served` reads (ADR-0295). `:unreadable`
  # is an assembly that raised; `nil` is no body to assemble.
  defp walk_response(envelope, events, usage_pair) do
    case assemble_response(envelope, events, usage_pair) do
      %Replay.Response{} = response -> {walk_response_blocks(response), response}
      other -> {[], other}
    end
  end

  defp assemble_response(%Envelope{} = envelope, events, usage_pair) when is_list(events) do
    {:ok, response} =
      Replay.response_from_events(events, envelope.ingress_dialect, usage: usage_pair)

    response
  rescue
    _exception -> :unreadable
  end

  # The resolved usage is handed over so replay does not decode the body a
  # second time only to extract it again.
  defp assemble_response(%Envelope{response_body: body} = envelope, _no_events, usage_pair)
       when is_binary(body) do
    {:ok, response} =
      Replay.response(body, envelope.ingress_dialect,
        stream: envelope.stream,
        http_status: envelope.http_status,
        usage: usage_pair
      )

    response
  rescue
    _exception -> :unreadable
  end

  defp assemble_response(%Envelope{}, _no_events, _usage_pair), do: nil

  defp walk_response_blocks(response) do
    Blocks.walk_response(response.blocks)
  rescue
    _exception -> []
  end

  defp classify(_decoded_request, %Envelope{egress_path: :system_one, auth_mode: :virtual_key}) do
    %{
      class: :utility,
      subclass: :system_one,
      method: :protocol,
      confidence: :exact,
      in_thread?: false
    }
  end

  defp classify(_decoded_request, %Envelope{egress_path: :system_one} = envelope) do
    purpose =
      get_in((envelope.routing_decision || %{}) |> Map.get(:feature_values, %{}), [
        :system_one,
        "purpose"
      ])

    class =
      if purpose in ~w(extraction_turn extraction_session),
        do: :ixway_classification,
        else: :ixway_routing

    %{
      class: class,
      subclass: nil,
      method: :internal_service,
      confidence: :exact,
      in_thread?: false
    }
  end

  # By route, exactly, like a `count_tokens` probe — and ahead of an asserted
  # agent, which would otherwise make it an in-thread subagent call.
  defp classify(_decoded_request, %Envelope{ingress_dialect: :openai_embeddings} = envelope),
    do: Classify.embeddings(%{key_role: envelope.key && envelope.key.role})

  defp classify(decoded_request, %Envelope{} = envelope) do
    session = envelope.session || %{}

    Classify.classify(decoded_request, %{
      agent_id: session[:agent_id],
      path: envelope.path,
      # Off the ETS-warmed key struct the hot path already resolved — the
      # extraction loop rule is structural, never a query and never prompt
      # text (ADR-0030).
      key_role: envelope.key && envelope.key.role
    })
  end

  @doc """
  The stored response a Responses request says it continues, bounded
  like every string read from someone else's bytes, or nil.

  Read here because here is where the body exists with capture off: the
  prefix graph links the request through it (`Ixway.Observe.PrefixGraph`).
  Only the Responses ingress has the field, so a body in another dialect
  that happens to carry the key is not read.
  """
  @spec previous_response_id(decoded_request :: term(), ingress_dialect :: atom() | nil) ::
          String.t() | nil
  def previous_response_id(%{"previous_response_id" => id}, :responses) when is_binary(id),
    do: BoundedString.bound_or_nil(id)

  def previous_response_id(_decoded_request, _ingress_dialect), do: nil

  @doc """
  The id of the last `item_reference` input item a Responses request sent,
  bounded, or nil.

  A client that stores its responses can resend each earlier output item
  as a reference to its id. Items are referenced in conversation order, so
  the last one names the latest earlier response the request carries, and
  the prefix graph finds the request that produced it
  (`Ixway.Observe.PrefixGraph`). Read here for the reason
  `previous_response_id/2` is, and only on the Responses ingress.
  """
  @spec item_reference_id(decoded_request :: term(), ingress_dialect :: atom() | nil) ::
          String.t() | nil
  def item_reference_id(%{"input" => input}, :responses) when is_list(input) do
    input
    |> Enum.reverse()
    |> Enum.find_value(fn item ->
      if Responses.item_reference?(item) and is_binary(item["id"]), do: item["id"]
    end)
    |> BoundedString.bound_or_nil()
  end

  def item_reference_id(_decoded_request, _ingress_dialect), do: nil

  defp class_fields(verdict) do
    %{
      request_class: Atom.to_string(verdict.class),
      request_subclass: verdict.subclass && Atom.to_string(verdict.subclass),
      class_method: Atom.to_string(verdict.method),
      class_confidence: Atom.to_string(verdict.confidence),
      in_thread: verdict.in_thread?
    }
  end

  # An egress path that synthesized its own response bytes hands us the
  # authoritative usage directly; only bytes we merely relayed are safe to
  # parse back. `nil` stays `nil` — absence must never read as a zero count.
  defp resolve_usage(%Envelope{usage_override: usage}, _dialect, _events) when is_map(usage) do
    {usage, usage}
  end

  defp resolve_usage(%Envelope{http_status: status}, dialect, events) when is_list(events) do
    dialect.extract_usage_from_events(status, events)
  end

  defp resolve_usage(%Envelope{} = envelope, dialect, _no_events) do
    dialect.extract_usage(envelope.stream, envelope.http_status, envelope.response_body)
  end

  # Apply the conditional evaluator's completion rule once, before both pricing
  # sides and persistence. Native unary decoders may omit this flag; translated
  # and interrupted decoders' explicit false must always win.
  defp financial_usage(%Envelope{routing_decision: %{feature_values: features}} = envelope, usage)
       when is_map(usage) do
    cond do
      features[:refusal_attempts] != nil ->
        Map.put(usage, "usage_complete", false)

      features[:economics] || features[:billing] ->
        Map.put_new(
          usage,
          "usage_complete",
          envelope.status == :ok and envelope.interrupted != true
        )

      true ->
        usage
    end
  end

  defp financial_usage(_, usage), do: usage

  # An envelope without one is a test constructing it by hand, or a caller
  # predating the id moving to dispatch; minting here keeps both working.
  defp row_id(%Envelope{request_ids: %{ours: id}}) when is_binary(id), do: Ecto.UUID.dump!(id)
  defp row_id(%Envelope{}), do: Ecto.UUID.bingenerate()

  # The provider's request id from its response headers, bounded like every
  # string read from someone else's bytes (ADR-0295). Some servers echo a
  # client's own `x-request-id`; an echo is the client's id, not the
  # provider's, so it is not recorded as one. Outside the hash chain: the
  # header cannot prove who minted it.
  defp upstream_id(%Envelope{request_ids: %{upstream: id}} = envelope) do
    case BoundedString.bound(id) do
      {:ok, id} -> unless client_request_id?(envelope, id), do: id
      _absent_or_invalid -> nil
    end
  end

  defp upstream_id(%Envelope{}), do: nil

  defp client_request_id?(%Envelope{request_headers: headers}, id) when is_list(headers) do
    Enum.any?(headers, fn {name, value} ->
      value == id and String.downcase(name) in ["x-request-id", "x-client-request-id"]
    end)
  end

  defp client_request_id?(%Envelope{}, _id), do: false

  defp base_fields(%Envelope{} = envelope) do
    session = envelope.session || %{}
    trace = CaptureContext.trace(session) || %{}

    %{
      id: row_id(envelope),
      virtual_key_id: envelope.key && Ecto.UUID.dump!(envelope.key.id),
      project_id: project_id(envelope, session),
      application_name: CaptureContext.assertion(session, :application_name),
      environment: CaptureContext.assertion(session, :environment),
      release: CaptureContext.assertion(session, :release),
      workflow_name: CaptureContext.assertion(session, :workflow_name),
      workflow_version: CaptureContext.assertion(session, :workflow_version),
      conversation_id: CaptureContext.assertion(session, :conversation_id),
      trace_id: trace[:trace_id],
      caller_span_id: trace[:parent_span_id],
      trace_flags: trace[:flags],
      tracestate_hash: trace[:tracestate_hash],
      capture_provenance: session[:provenance],
      # Set by the observe producer's degrade watermark, which strips the body
      # before it reaches the walk below: the row's missing blocks are a
      # capacity loss, not a body shape the walk does not cover.
      request_body_shed: session[:request_body_shed] == true,
      session_id: session[:id],
      agent_id: session[:agent_id],
      parent_agent_id: session[:parent],
      session_source: session[:source],
      # Capture-intrinsic: Claude Code asserts both in `metadata.user_id`, and
      # with raw capture off in production the body is gone afterwards. The
      # "spend by user" report has no other source.
      account_uuid: session[:account_uuid],
      device_id: session[:device_id],
      # The client's own answer to "who" — OpenAI `user` or `x-ixway-user` —
      # with which channel said it (`header` | `body` | `none`). An
      # assertion for attribution (ADR-0065 D2), never an input to billing.
      asserted_user: session[:asserted_user],
      asserted_user_source: session[:asserted_user_source],
      requested_model: envelope.requested_model,
      resolved_model: envelope.resolved_model,
      backend_id: envelope.backend_id,
      ingress_dialect: to_string(envelope.ingress_dialect),
      inflight_at_dispatch: envelope.inflight_at_dispatch,
      egress_path: envelope.egress_path && to_string(envelope.egress_path),
      stream: envelope.stream,
      status: to_string(envelope.status),
      http_status: envelope.http_status,
      error: envelope.error,
      requested_at: envelope.requested_at,
      upstream_started_at: envelope.upstream_started_at,
      first_byte_at: envelope.first_byte_at,
      completed_at: envelope.completed_at,
      policy_source: to_string(policy_source(envelope)),
      routing_decision:
        envelope.routing_decision && RoutingDecision.to_map(envelope.routing_decision),
      shape_arm: shape_field(envelope, :arm),
      shape_outcome: shape_field(envelope, :outcome),
      shape_detail: shape_detail(envelope),
      prompt_cache_arm: prompt_cache_field(envelope, :arm),
      prompt_cache_outcome: prompt_cache_field(envelope, :outcome),
      prompt_cache_detail: prompt_cache_detail(envelope),
      optimization_cost_micro: optimization_cost_micro(envelope),
      semantic_cache_net_saving_micro: semantic_cache_net_saving_micro(envelope),
      economic_admission: economic_admission(envelope),
      interrupted: envelope.interrupted || false,
      client_retry_count: envelope.client_retry_count,
      upstream_request_id: upstream_id(envelope),
      auth_mode: envelope.auth_mode && to_string(envelope.auth_mode),
      upstream_credential_fp: upstream_credential_fp(envelope),
      idempotency_key: idempotency_key(envelope)
    }
  end

  defp project_id(envelope, session) do
    id = session[:project_id] || (envelope.key && envelope.key.project_id) || Project.default_id()
    Ecto.UUID.dump!(id)
  end

  # The routing decision carries the billing-side tag; an envelope built
  # without one (a hand-made test envelope, a gateway error before routing)
  # settles under the default.
  defp policy_source(%Envelope{routing_decision: %{policy_source: source}})
       when not is_nil(source),
       do: source

  defp policy_source(%Envelope{}), do: :oss_default

  # Request shaping, as written by `Ixway.Shape.Result.to_envelope/1`. Rows
  # settled before shaping existed, and envelopes that never reached the
  # shaping stage, carry NULL in all three columns — never a guessed arm.
  defp shape_field(%Envelope{shape: %{} = shape}, field) do
    case Map.get(shape, field) do
      nil -> nil
      value -> to_string(value)
    end
  end

  defp shape_field(%Envelope{}, _field), do: nil

  defp prompt_cache_field(%Envelope{shape: %{prompt_cache: %{} = cache}}, field) do
    case Map.get(cache, field) do
      nil -> nil
      value -> to_string(value)
    end
  end

  defp prompt_cache_field(%Envelope{}, _field), do: nil

  defp prompt_cache_detail(%Envelope{shape: %{prompt_cache: %{} = cache}}) do
    %{
      "markers_before" => Map.get(cache, :markers_before, 0),
      "markers_after" => Map.get(cache, :markers_after, 0),
      "removed" => Map.get(cache, :removed, 0),
      "reason" => Map.get(cache, :reason),
      "classifier_revision" => Map.get(cache, :classifier_revision)
    }
  end

  defp prompt_cache_detail(%Envelope{}), do: nil

  defp optimization_cost_micro(%Envelope{
         routing_decision: %{semantic_cache: %{ixway_cost_micro: cost}}
       })
       when is_integer(cost),
       do: cost

  defp optimization_cost_micro(%Envelope{}), do: nil

  defp semantic_cache_net_saving_micro(%Envelope{
         routing_decision: %{semantic_cache: %{net_saving_micro: saving}}
       })
       when is_integer(saving),
       do: saving

  defp semantic_cache_net_saving_micro(%Envelope{}), do: nil

  defp economic_admission(%Envelope{routing_decision: %{economic_admission: decision}}),
    do: decision

  defp economic_admission(%Envelope{}), do: nil

  defp shape_detail(%Envelope{shape: %{} = shape}) do
    %{
      "candidates" => Map.get(shape, :candidates, 0),
      "elapsed_us" => Map.get(shape, :elapsed_us, 0),
      "blocks" =>
        for block <- Map.get(shape, :blocks, []) do
          %{
            "message_index" => block.message_index,
            "block_index" => block.block_index,
            "kind" => to_string(block.kind),
            "family" => to_string(block.family),
            "bytes_before" => block.bytes_before,
            "bytes_after" => block.bytes_after
          }
          # A lossy block names its markers, so a retrieval can
          # be tied back to the block that minted it; a lossless block
          # carries none and its row is unchanged.
          |> with_markers(Map.get(block, :markers, []))
        end
    }
  end

  defp shape_detail(%Envelope{}), do: nil

  defp with_markers(block, []), do: block
  defp with_markers(block, markers), do: Map.put(block, "markers", markers)

  # Only under `client_passthrough`, where the caller's own credential is what
  # bills upstream and is therefore per-request knowledge. Every other mode
  # uses the backend's configured credential, which is knowable from config
  # and does not belong on every row.
  #
  # A fingerprint, never the value — the capture scrubbing rule applies to anything
  # derived from a credential, not just to the stored header.
  defp upstream_credential_fp(%Envelope{auth_mode: :claude_subscription_relay} = envelope),
    do: envelope.request_ids[:upstream_credential_fp]

  defp upstream_credential_fp(%Envelope{auth_mode: :client_passthrough} = envelope) do
    envelope.request_headers
    |> List.wrap()
    |> Enum.find_value(fn {name, value} ->
      String.downcase(name) in ["authorization", "x-api-key"] && value
    end)
    |> case do
      nil -> nil
      value -> Ixway.Observe.credential_fingerprint(value)
    end
  end

  defp upstream_credential_fp(%Envelope{}), do: nil

  defp usage_fields(usage, usage_json) do
    %{
      usage: usage,
      usage_json: usage_json,
      input_includes_cached: usage && usage["input_includes_cached"]
    }
  end

  # Recorded hardware facts keep their dispatch identity and budget even when
  # operators edit or remove the backend before settlement. Hardware estimates
  # require allocation proof; token tariffs retain their existing authority.
  #
  # Which basis applies is `Ixway.Pricing.Basis.choose/1`, shared with the
  # Route inspector so the two cannot drift; what each basis costs is here.
  defp cost_for(envelope, usage, facts) do
    costing = resolved_cost(envelope, usage, facts)

    features =
      if envelope.routing_decision, do: envelope.routing_decision.feature_values, else: %{}

    if features[:refusal_attempts] || unresolved_credit_attempts?(features) do
      Map.merge(costing, %{
        cost_usd: nil,
        provenance: nil,
        unpriced: true,
        row_ids: [],
        basis: "fallback_attempts_unallocated"
      })
    else
      costing
    end
  end

  defp unresolved_credit_attempts?(%{
         codex_credit_attempts: [_],
         codex_cost_basis: :codex_purchased_credits
       }),
       do: false

  defp unresolved_credit_attempts?(features), do: Map.has_key?(features, :codex_credit_attempts)

  defp resolved_cost(envelope, usage, facts) do
    case Basis.choose(envelope) do
      {:resource_evidence, evidence, backend} ->
        fenced_resource_cost(envelope, usage, evidence, backend)

      {:route_tariff, economics} ->
        conditional_cost(envelope, usage, economics)

      {:judgment, basis} ->
        JudgmentBilling.cost(usage, basis)

      # What a subscription request costs is the operator's subscription
      # pricing policy (ADR-0300): unpriced, $0 or an API estimate.
      :subscription ->
        UndeclaredPrice.subscription_cost(envelope, usage)

      :codex_purchased_credits ->
        %{
          cost_usd: nil,
          provenance: nil,
          unpriced: true,
          line_items: [],
          row_ids: [],
          basis: "codex_purchased_credits"
        }

      # A backend that declares hardware facts is priced from them rather than
      # from the catalog: llm_db has no price for a model running on your own
      # Mac Mini, and the table lookup would correctly return UNPRICED forever.
      # The amortized-at-observed-utilization basis is the one to report on.
      {:hardware, model} ->
        on_prem_cost(model, envelope.backend_id, envelope, usage)

      {:native_batch, basis} ->
        native_batch_cost(envelope, usage, basis)

      :price_table ->
        standard_catalog_cost(envelope, usage, facts)
    end
  end

  # A price-table total is a total only for the standard request the rows
  # describe (ADR-0277 decisions 3 to 6). A known nonstandard billed mode
  # keeps its token lines and settles unpriced with the mode as its reason; a
  # fee the catalogue prices but nothing metered keeps the priced lines and
  # records their sum as a floor, never a total. Every outcome names the
  # evaluator that produced it.
  defp standard_catalog_cost(envelope, usage, {usage_json, request, events}) do
    mode = BilledMode.read(envelope, usage_json, request, events)
    priced_fees = priced_fees(envelope, mode)
    priced_usage = BilledMode.priced_usage(usage, mode, priced_fees)
    costing = catalog_cost(envelope, priced_usage)
    # A local pricing policy outcome names its setting beside the version.
    breakdown = Map.merge(%{"pricing_version" => Tariff.version()}, costing[:breakdown] || %{})

    case BilledMode.nonstandard_reason(mode) do
      nil ->
        fee_coverage(
          costing,
          unmetered(mode, priced_fees),
          breakdown,
          priced_usage != usage && fn -> catalog_cost(envelope, usage) end
        )

      reason ->
        Map.merge(costing, %{
          cost_usd: nil,
          provenance: nil,
          unpriced: true,
          row_ids: [],
          basis: "catalog_mode_unpriced",
          breakdown: Map.put(breakdown, "reason", reason)
        })
    end
  end

  defp fee_coverage(%{unpriced: false} = costing, [], breakdown, _tokens),
    do: Map.put(costing, :breakdown, breakdown)

  defp fee_coverage(%{unpriced: false} = costing, unmetered, breakdown, _tokens),
    do: partial(costing, unmetered, breakdown)

  # A reported count with no rate in force to price it is a fee nothing
  # meters, too: the tokens alone may still have a floor.
  defp fee_coverage(costing, unmetered, breakdown, tokens) when is_function(tokens, 0) do
    case tokens.() do
      %{unpriced: false} = tokens ->
        partial(tokens, Enum.uniq(unmetered ++ ["web_search"]), breakdown)

      _unpriced ->
        Map.put(costing, :breakdown, breakdown)
    end
  end

  defp fee_coverage(costing, _unmetered, breakdown, _tokens),
    do: Map.put(costing, :breakdown, breakdown)

  defp partial(costing, unmetered, breakdown) do
    floor = Enum.reduce(costing.line_items, Decimal.new(0), &Decimal.add(&2, &1.usd))

    Map.merge(costing, %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      row_ids: [],
      basis: "catalog_partial",
      breakdown:
        Map.merge(breakdown, %{
          "coverage" => "partial",
          "priced_usd" => decimal_string(floor),
          "unmetered" => unmetered,
          "reason" => "fee_unmetered"
        })
    })
  end

  defp unmetered(%{unmetered: used}, priced_fees), do: Enum.filter(used, &(&1 in priced_fees))

  # The fees the catalogue prices for this route (a hosted tool the catalogue
  # does not price is not a fee). A backend with no declared provider
  # has no catalogue to ask; a web search rate in force is the evidence then.
  defp priced_fees(%Envelope{} = envelope, %{fees: fees, unmetered: unmetered}) do
    if unmetered != [] or Enum.any?(fees, fn {_name, count} -> count > 0 end),
      do: priced_fees(envelope),
      else: []
  end

  defp priced_fees(%Envelope{} = envelope) do
    model = envelope.resolved_model || envelope.requested_model

    with {:ok, backend} <- Registry.dispatch_backend(envelope.backend_id),
         provider when not is_nil(provider) <- Backend.logical_provider(backend),
         {:ok, entry} <- LLMDB.model(provider, model),
         {:ok, %{rates: rates, set_aside: set_aside}} <- CatalogRates.standard(entry) do
      for({:fee, name} <- set_aside, do: name) ++
        if(Map.has_key?(rates, "web_search"), do: ["web_search"], else: [])
    else
      _ ->
        case Table.resolve(model, "web_search", envelope.requested_at, envelope.backend_id) do
          {:ok, _} -> ["web_search"]
          :unpriced -> []
        end
    end
  end

  defp fenced_resource_cost(envelope, usage, evidence, backend) do
    with true <- valid_resource_evidence?(evidence),
         true <- is_map(backend) and Backend.local?(backend),
         true <- OnPrem.ledger_basis_complete?(backend),
         true <- backend.max_parallel == 1,
         [interval] <- final_resource_intervals(evidence, envelope.backend_id),
         true <- resource_value(interval, :ledger_basis_complete) == true,
         true <- resource_value(interval, :resource_key) == Backend.capacity_key(backend),
         true <- matching_resource_times?(interval, envelope),
         declared when is_map(declared) <-
           OnPrem.declared_facts(resource_value(interval, :cost_model)),
         true <- OnPrem.model_complete?(declared),
         true <- declared == OnPrem.declared_facts(backend.cost_model) do
      serialized_on_prem_cost(declared, envelope.backend_id, envelope, usage)
    else
      _ -> incomplete_resource_cost()
    end
  end

  defp valid_resource_evidence?(evidence) do
    intervals = resource_value(evidence, :intervals)

    resource_value(evidence, :version) == 1 and resource_value(evidence, :complete) == true and
      is_list(intervals) and length(intervals) <= 16 and Enum.all?(intervals, &is_map/1)
  end

  defp final_resource_intervals(evidence, backend_id),
    do:
      evidence
      |> resource_value(:intervals)
      |> Enum.filter(&(resource_value(&1, :backend_id) == backend_id))

  defp matching_resource_times?(interval, envelope) do
    same_resource_time?(
      resource_value(interval, :upstream_started_at),
      envelope.upstream_started_at
    ) and
      same_resource_time?(resource_value(interval, :completed_at), envelope.completed_at) and
      DateTime.compare(envelope.completed_at, envelope.upstream_started_at) != :lt
  end

  defp same_resource_time?(value, %DateTime{} = expected) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, actual, _offset} -> DateTime.compare(actual, expected) == :eq
      _ -> false
    end
  end

  defp same_resource_time?(_value, _expected), do: false

  defp resource_fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      :error -> Map.fetch(map, Atom.to_string(key))
      result -> result
    end
  end

  defp resource_fetch(_map, _key), do: :error

  defp resource_value(map, key) do
    case resource_fetch(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  defp incomplete_resource_cost do
    %{
      cost_usd: nil,
      provenance: nil,
      unpriced: true,
      line_items: [],
      row_ids: [],
      basis: nil,
      breakdown: %{
        "allocation_status" => "incomplete_resource_basis",
        "source" => "declared_power_estimate"
      }
    }
  end

  defp native_batch_cost(envelope, usage, basis) do
    costing = catalog_cost(envelope, usage)
    multiplier = Decimal.new(to_string(basis["price_multiplier"]))

    if costing.unpriced do
      Map.put(costing, :basis, "native_batch_unpriced")
    else
      costing
      |> Map.put(:cost_usd, Decimal.mult(costing.cost_usd, multiplier))
      |> Map.put(
        :line_items,
        Enum.map(costing.line_items, fn line ->
          %{
            line
            | usd: Decimal.mult(line.usd, multiplier),
              usd_per_million: Decimal.mult(line.usd_per_million, multiplier)
          }
        end)
      )
      |> Map.put(:basis, "native_batch_declared_multiplier")
    end
  end

  defp conditional_cost(envelope, usage, economics) do
    key =
      Tariffs.key(%{
        backend: to_string(envelope.backend_id),
        model: to_string(envelope.resolved_model)
      })

    case economics["tariffs"][key] do
      nil ->
        %{
          cost_usd: nil,
          provenance: nil,
          unpriced: true,
          line_items: [],
          row_ids: [],
          basis: "tariff_missing"
        }

      tariff ->
        Tariff.cost(tariff, usage, economics["terms"])
    end
  end

  defp catalog_cost(%Envelope{} = envelope, usage) do
    evidence =
      resource_value(
        resource_value(envelope.routing_decision, :feature_values),
        :local_resource_usage
      )

    # A self-hosted token route prices at declared rates and the local
    # pricing policy for any meter without one (ADR-0300).
    cost =
      if valid_resource_evidence?(evidence) and
           Enum.any?(final_resource_intervals(evidence, envelope.backend_id), fn interval ->
             resource_value(interval, :local_token_default) == true and
               matching_resource_times?(interval, envelope)
           end),
         do: &UndeclaredPrice.local_cost/4,
         else: &Pricing.cost/4

    cost.(
      envelope.resolved_model || envelope.requested_model,
      usage,
      envelope.requested_at,
      envelope.backend_id
    )
  end

  defp on_prem_cost(model, backend_id, %Envelope{} = envelope, usage) do
    case Registry.dispatch_backend(backend_id) do
      {:ok, backend} ->
        if OnPrem.ledger_basis_complete?(backend),
          do: serialized_on_prem_cost(model, backend_id, envelope, usage),
          else: incomplete_resource_cost()

      _ ->
        serialized_on_prem_cost(model, backend_id, envelope, usage)
    end
  end

  defp serialized_on_prem_cost(model, backend_id, %Envelope{} = envelope, usage) do
    case OnPrem.compute(model, backend_id, duration_ms(envelope)) do
      {:ok, breakdown} when not is_nil(:erlang.map_get(:amortized_observed, breakdown)) ->
        %{
          cost_usd: breakdown.amortized_observed,
          provenance: "amortized",
          unpriced: false,
          line_items: [],
          row_ids: [],
          basis: to_string(OnPrem.reporting_basis()),
          breakdown: breakdown
        }

      {:ok, breakdown} ->
        # Hardware declared, but not enough utilization history to divide by.
        # UNPRICED with the bases we *can* compute attached, rather than a
        # confident number derived from no measurement.
        %{
          cost_usd: nil,
          provenance: nil,
          unpriced: true,
          line_items: [],
          row_ids: [],
          basis: nil,
          breakdown: breakdown
        }

      :unknown ->
        catalog_cost(envelope, usage)
    end
  end

  defp duration_ms(%Envelope{
         upstream_started_at: %DateTime{} = from,
         completed_at: %DateTime{} = to
       }),
       do: max(DateTime.diff(to, from, :millisecond), 0)

  defp duration_ms(%Envelope{}), do: 0

  defp cost_fields(costing) do
    %{
      cost_usd: costing.cost_usd,
      cost_provenance: costing.provenance,
      unpriced: costing.unpriced,
      cost_basis: Map.get(costing, :basis),
      cost_breakdown: costing |> Map.get(:breakdown) |> encode_breakdown(),
      # Which price rows produced this number, and what each contributed. The
      # counterfactual half recorded exactly this from the start; the actual
      # half threw it away, so "savings ledger, auditable end to end" was
      # auditable at one end. Re-derivation depended on price rows being
      # append-only *by convention*, and could not tell a changed table from a
      # miscomputation.
      # Dumped: the ledger insert is schemaless, so a uuid column wants the
      # 16-byte binary rather than the string form.
      cost_row_ids: costing |> Map.get(:row_ids, []) |> dump_ids(),
      cost_line_items: encode_line_items(Map.get(costing, :line_items))
    }
  end

  defp encode_row_id(<<_::binary-size(16)>> = raw), do: Ecto.UUID.load!(raw)
  defp encode_row_id(id), do: id

  defp dump_ids(nil), do: []

  defp dump_ids(ids) do
    ids
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn
      <<_::binary-size(16)>> = raw -> raw
      id when is_binary(id) -> Ecto.UUID.dump!(id)
    end)
  end

  defp encode_line_items(nil), do: nil
  defp encode_line_items([]), do: nil

  defp encode_line_items(items) do
    Enum.map(items, fn item ->
      %{
        "usage_type" => to_string(item.usage_type),
        "tokens" => item.tokens,
        "usd" => decimal_string(item.usd),
        "row_id" => encode_row_id(item.row_id)
      }
      |> tariff_line(item)
      |> iteration_line(item)
    end)
  end

  defp iteration_line(line, %{iteration_index: index, iteration_type: type}),
    do: Map.merge(line, %{"iteration_index" => index, "iteration_type" => type})

  defp iteration_line(line, _), do: line

  defp tariff_line(line, %{component_id: component, usd_per_million: rate, provenance: provenance}) do
    Map.merge(line, %{
      "component_id" => component,
      "usd_per_million" => decimal_string(rate),
      "provenance" => provenance
    })
  end

  defp tariff_line(line, _), do: line

  defp encode_breakdown(nil), do: nil

  defp encode_breakdown(%{"tariff_revision" => _} = breakdown), do: breakdown
  defp encode_breakdown(%{"allocation_status" => _} = breakdown), do: breakdown
  defp encode_breakdown(%{"pricing_version" => _} = breakdown), do: breakdown
  defp encode_breakdown(%{"undeclared_price" => _} = breakdown), do: breakdown

  defp encode_breakdown(%{} = breakdown) do
    %{
      "marginal_usd" => decimal_string(breakdown.marginal),
      "amortized_observed_usd" => decimal_string(breakdown.amortized_observed),
      "amortized_saturated_usd" => decimal_string(breakdown.amortized_saturated),
      "utilization" => breakdown.utilization,
      "duration_ms" => breakdown.duration_ms,
      "source" => "declared_power_estimate",
      "physical_utilization" => nil
    }
  end

  defp decimal_string(nil), do: nil
  defp decimal_string(%Decimal{} = decimal), do: Decimal.to_string(decimal, :normal)

  # A cost the pricing policy supplied, not a declared price, records its
  # baseline but no saving (ADR-0300): Savings counts it on its own row.
  defp saving_actual(costing) do
    if UndeclaredPrice.counts_toward_savings?(costing[:basis]), do: costing.cost_usd
  end

  defp counterfactual_fields(nil) do
    %{
      baseline_model: nil,
      baseline_cost_usd: nil,
      saving_usd: nil,
      counterfactual: nil,
      # No baseline declared is not a priced baseline of zero. Without a
      # column, every savings aggregate silently summed over the rows it could
      # price and rendered the result as a total.
      baseline_unpriced: true
    }
  end

  defp counterfactual_fields(counterfactual) do
    %{
      baseline_model: counterfactual.baseline_model,
      baseline_cost_usd: counterfactual.baseline_cost_usd,
      saving_usd: counterfactual.saving_usd,
      baseline_unpriced: counterfactual.unpriced,
      counterfactual: %{
        "methodology_version" => counterfactual.methodology_version,
        "unpriced" => counterfactual.unpriced,
        "inputs" => counterfactual.inputs
      }
    }
  end
end
