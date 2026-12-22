defmodule Plumbline.Api.Ixway.Client.DisclosureTest do
  use Plumbline.APICase, async: true

  public_api Ixway.Client.Disclosure do
    @struct [
      backend: :required,
      decision_id: :required,
      model: :required,
      policy: :required,
      reason: :required,
      request_id: :optional,
      session_id: :required
    ]
    @type t() :: %Ixway.Client.Disclosure{
            backend: String.t(),
            decision_id: String.t(),
            model: String.t(),
            policy: String.t(),
            reason: String.t(),
            request_id: String.t() | nil,
            session_id: String.t()
          }
    @spec parse(Req.Response.t() | map() | [{term(), term()}]) ::
            {:ok, t()} | {:error, :not_intent_response}
  end
end
