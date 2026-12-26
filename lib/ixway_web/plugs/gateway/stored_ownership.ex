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

  # A reference this check did not look at must not go upstream, so a request
  # naming more than it will look up is refused.
  @max_references 10_000

  # The first event of a stream carries the response with its id first.
  @stream_id ~r/\A[^{]*\{[^{}]*"response"\s*:\s*\{\s*"id"\s*:\s*"([^"\\]{1,255})"/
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
    readings = Enum.reject([parsed, last], &is_nil/1)

    %{
      references: readings |> Enum.flat_map(&Responses.stored_references/1) |> Enum.uniq(),
      stores_reply?: Enum.any?(readings, &(&1["store"] != false))
    }
  end

  def facts(_dialect_id, _parsed, _last), do: %{references: [], stores_reply?: false}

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
        {reason, reference} -> {:refused, refuse(context, reason, reference)}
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

  defp violation(%{stored: %{references: references}} = context) do
    if length(references) > @max_references do
      {:too_many_references, {:item, nil}}
    else
      reference = StoredResponses.foreign(references, StoredResponses.owner(context.key))
      reference && {:other_project, reference}
    end
  end

  defp refuse(context, reason, {kind, _id} = reference) do
    {status, error} = error(reason, reference)
    Response.count_refusal("stored_response")

    features =
      Map.put(context.decision.feature_values, :stored_response_refusal, %{
        reason: reason,
        reference: kind
      })

    conn = Response.json_resp(context.conn, status, %{"error" => error})
    context = %{context | decision: %{context.decision | feature_values: features}}
    Response.settle_gateway_error(context, conn, status, [], error["message"])
  end

  defp error(:too_many_references, _reference) do
    {400,
     openai_error(
       "input names more than #{@max_references} stored items; send their content without ids instead",
       "input",
       nil
     )}
  end

  defp error(:other_project, {:previous_response_id, id}) do
    {400,
     openai_error(
       "Previous response with id '#{id}' not found.",
       "previous_response_id",
       "previous_response_not_found"
     )}
  end

  defp error(:other_project, {:item, id}),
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

  Runs when the relay ends, so a stream the client dropped is covered.
  """
  @spec record(
          relay :: map(),
          context :: map(),
          result :: Result.t(),
          target :: RoutingDecision.target() | nil
        ) :: map()
  def record(relay, %{stored: %{stores_reply?: true}} = context, result, %{backend: backend_id}) do
    with %Result{origin: :upstream, http_status: status} when status in 200..299 <- result,
         {:ok, backend} <- Registry.dispatch_backend(backend_id),
         true <- StoredResponses.records?(backend) do
      ids = List.wrap(reply_id(context.stream, result.body))
      StoredResponses.put(ids, StoredResponses.owner(context.key), context.requested_at)
      Map.put(relay, :stored_reply, true)
    else
      _not_stored -> relay
    end
  end

  def record(relay, _context, _result, _target), do: relay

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
