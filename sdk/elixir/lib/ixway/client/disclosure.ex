defmodule Ixway.Client.Disclosure do
  @moduledoc """
  The concrete ixway routing decision disclosed on an intent response.

  Parsing is case-insensitive and accepts a header map, a list of header
  tuples, or a `Req.Response`.
  """

  alias Ixway.Client.Headers

  @typedoc "The session-pinned model resolution returned by ixway."
  @type t() :: %__MODULE__{
          session_id: String.t(),
          model: String.t(),
          backend: String.t(),
          policy: String.t(),
          reason: String.t(),
          decision_id: String.t(),
          request_id: String.t() | nil
        }

  @enforce_keys [:session_id, :model, :backend, :policy, :reason, :decision_id]
  defstruct [:session_id, :model, :backend, :policy, :reason, :decision_id, :request_id]

  @doc "Parses ixway's routing disclosure headers."
  @spec parse(Req.Response.t() | map() | [{term(), term()}]) ::
          {:ok, t()} | {:error, :not_intent_response}
  def parse(headers) do
    with session_id when is_binary(session_id) <- Headers.get(headers, "x-ixway-session-id"),
         model when is_binary(model) <- Headers.get(headers, "x-ixway-resolved-model"),
         backend when is_binary(backend) <- Headers.get(headers, "x-ixway-resolved-backend"),
         policy when is_binary(policy) <- Headers.get(headers, "x-ixway-policy"),
         reason when is_binary(reason) <- Headers.get(headers, "x-ixway-resolution-reason"),
         decision_id when is_binary(decision_id) <- Headers.get(headers, "x-ixway-decision-id") do
      {:ok,
       %__MODULE__{
         session_id: session_id,
         model: model,
         backend: backend,
         policy: policy,
         reason: reason,
         decision_id: decision_id,
         request_id: Headers.get(headers, "x-ixway-request-id")
       }}
    else
      _missing -> {:error, :not_intent_response}
    end
  end
end
