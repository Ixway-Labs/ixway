defmodule IxwayWeb.Plugs.Gateway.StoredOwnership do
  @moduledoc """
  Keeps one project from continuing another's stored Responses state through
  a provider credential they share (`Ixway.Gateway.StoredResponses`).

  The check runs before the first candidate, when one of them would look the
  ids up. A target that enters later is held to it by `check_attempt/2`, and
  passed over. A refusal is answered in the words OpenAI uses for an id that
  does not exist; the recorded decision says what happened.
  """

  alias Ixway.Dialect.Responses
  alias Ixway.Egress
  alias Ixway.Egress.Result
  alias Ixway.Gateway.{Registry, RoutingDecision, StoredResponses}
  alias Ixway.JSON.Object
  alias IxwayWeb.Plugs.Gateway.{Response, Upstream}

  # The first event of a stream carries the response with its id first.
  @stream_id ~r/\A[^{]*\{[^{}]*"response"\s*:\s*\{\s*"id"\s*:\s*"([^"\\]{1,255})"/
  # Never inside a JSON string, whose quotes are escaped. It can still belong to
  # a nested object, so a match is confirmed by decoding.
  @store_false ~r/"store"\s*:\s*false/
  @reply_id ~r/\A\s*\{\s*"id"\s*:\s*"([^"\\]{1,255})"/

  @typedoc "What the attempt loop and settlement need from the request body."
  @type facts :: %{references: [Responses.stored_reference()], stores_reply?: boolean()}

  @doc """
  Reads the ids a request names and whether its reply will be stored.

  `last` is the body as a reader that keeps the last of duplicate members
  sees it, or nil without duplicates (`Ixway.JSON.Object.decode_readings/1`).
  Both readings count, because the provider gets the client's bytes.
  """
  @spec facts(dialect_id :: atom(), parsed :: map(), last :: map() | nil) :: facts()
  def facts(:responses, parsed, last) do
    %{
      references: references(parsed, last),
      stores_reply?: parsed["store"] != false or (last != nil and last["store"] != false)
    }
  end

  def facts(_dialect_id, _parsed, _last), do: %{references: [], stores_reply?: false}

  defp references(parsed, nil), do: Responses.stored_references(parsed)

  defp references(parsed, last),
    do: Enum.uniq(Responses.stored_references(parsed) ++ Responses.stored_references(last))

  @doc "Notes in the decision that the client turned storage off, for the ledger's readers."
  @spec put_store(features :: map(), dialect_id :: atom(), facts :: facts()) :: map()
  def put_store(features, :responses, %{stores_reply?: false}),
    do: Map.put(features, :responses_store, false)

  def put_store(features, _dialect_id, _facts), do: features

  @doc """
  Answers a request that names another project's stored state, or lets it go on.

  It is refused only when a candidate would look the ids up. When none would,
  the request reaches nobody's stored state and gets its ordinary answer,
  whoever owns the id.
  """
  @spec admit(context :: map(), candidates :: [RoutingDecision.target()]) ::
          {:ok, map()} | {:refused, Plug.Conn.t()}
  def admit(%{stored: %{references: []}} = context, _candidates), do: {:ok, context}

  def admit(context, candidates) do
    if Enum.any?(candidates, &looks_up?(context, &1)) do
      case violation(context) do
        nil -> {:ok, put_in(context.stored[:checked?], true)}
        reference -> {:refused, refuse(context, reference)}
      end
    else
      {:ok, context}
    end
  end

  @doc """
  Holds one attempt to the same rule, for a target `admit/2` did not see: a
  fallback that enters later, or a backend whose credential changed meanwhile.
  """
  @spec check_attempt(context :: map(), target :: RoutingDecision.target()) ::
          :ok | {:error, :stored_state_not_owned}
  def check_attempt(%{stored: %{references: [_ | _]} = stored} = context, target)
      when not is_map_key(stored, :checked?) do
    if looks_up?(context, target) and violation(context) != nil,
      do: {:error, :stored_state_not_owned},
      else: :ok
  end

  def check_attempt(_context, _target), do: :ok

  # Whether the target takes the client's items as they are, on a credential
  # whose stored objects other projects may share. Translation sends content
  # and no ids.
  defp looks_up?(context, target) do
    with {:ok, backend} <- Registry.dispatch_backend(target.backend),
         true <- StoredResponses.records?(backend),
         {:ok, module} <- Upstream.egress_module(context, backend) do
      module != Egress.ReqLLM or Egress.ReqLLM.native_responses_target?(backend, target.model)
    else
      _not_native -> false
    end
  end

  # Every id is looked up; the request body limit bounds how many there are.
  defp violation(context),
    do: StoredResponses.foreign(context.stored.references, StoredResponses.owner(context.key))

  defp refuse(context, {kind, _id} = reference) do
    {status, error} = error(reference)
    Response.count_refusal("stored_response")

    features =
      Map.put(context.decision.feature_values, :stored_response_refusal, %{
        reason: :other_project,
        reference: kind
      })

    conn = Response.json_resp(context.conn, status, %{"error" => error})
    context = %{context | decision: %{context.decision | feature_values: features}}
    Response.settle_gateway_error(context, conn, status, [], error["message"])
  end

  defp error({:previous_response_id, id}) do
    {400,
     openai_error(
       "Previous response with id '#{id}' not found.",
       "previous_response_id",
       "previous_response_not_found"
     )}
  end

  defp error({:comparison_response_id, id}) do
    {400,
     openai_error(
       "Response with id '#{id}' not found.",
       "prompt_cache_options.comparison_response_id",
       nil
     )}
  end

  defp error({:item, id}),
    do: {404, openai_error("Item with id '#{id}' not found.", "input", nil)}

  defp openai_error(message, param, code),
    do: %{
      "message" => message,
      "type" => "invalid_request_error",
      "param" => param,
      "code" => code
    }

  @doc """
  Records the relayed reply's id for the key's project, when the provider
  stored it, and marks the relay facts so settlement records its item ids.

  A reply that says `store: false` of itself is not recorded, and the decision
  says so to the ledger's readers. Some servers store nothing and reuse item
  ids, which would otherwise become the first project's. A reply that does not
  say counts as stored. Runs when the relay ends, so a stream the client
  dropped is covered.
  """
  @spec record(
          relay :: map(),
          decision :: RoutingDecision.t(),
          context :: map(),
          result :: Result.t(),
          target :: RoutingDecision.target() | nil
        ) :: {map(), RoutingDecision.t()}
  def record(
        relay,
        decision,
        %{stored: %{stores_reply?: true}} = context,
        result,
        %{backend: backend_id}
      ) do
    with %Result{origin: :upstream, http_status: status} when status in 200..299 <- result,
         {:ok, backend} <- Registry.dispatch_backend(backend_id),
         true <- StoredResponses.records?(backend) do
      if unstored_reply?(context.stream, result.body) do
        features = Map.put(decision.feature_values, :responses_store, false)
        {relay, %{decision | feature_values: features}}
      else
        ids = List.wrap(reply_id(context.stream, result.body))
        StoredResponses.put(ids, StoredResponses.owner(context.key), context.requested_at)
        {Map.put(relay, :stored_reply, true), decision}
      end
    else
      _not_recorded -> {relay, decision}
    end
  end

  def record(relay, decision, _context, _result, _target), do: {relay, decision}

  defp unstored_reply?(true, body) when is_binary(body) do
    event = first_event(body)

    Regex.match?(@store_false, event) and
      match?({:ok, %{"response" => %{"store" => false}}}, Object.decode(event))
  end

  defp unstored_reply?(false, body) when is_binary(body) do
    Regex.match?(@store_false, body) and match?({:ok, %{"store" => false}}, Object.decode(body))
  end

  defp unstored_reply?(_stream, _body), do: false

  # The data of a stream's first event, which carries the response object.
  defp first_event(body) do
    case :binary.match(body, "{") do
      {start, _length} ->
        rest = binary_part(body, start, byte_size(body) - start)
        rest |> :binary.split("\n") |> hd()

      :nomatch ->
        ""
    end
  end

  @doc "The id a relayed Responses reply gives itself, or nil when the bytes end before it."
  @spec reply_id(stream? :: boolean(), body :: binary() | nil) :: String.t() | nil
  def reply_id(true, body) when is_binary(body), do: capture(@stream_id, body)

  def reply_id(false, body) when is_binary(body) do
    with nil <- capture(@reply_id, body),
         {:ok, %{"id" => id}} <- Object.decode(body) do
      id
    else
      id when is_binary(id) -> id
      _unreadable -> nil
    end
  end

  def reply_id(_stream, _body), do: nil

  defp capture(pattern, body) do
    case Regex.run(pattern, body, capture: :all_but_first) do
      [id] -> id
      nil -> nil
    end
  end
end
