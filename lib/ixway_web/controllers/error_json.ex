defmodule IxwayWeb.ErrorJSON do
  @moduledoc """
  The JSON body Phoenix renders when an exception escapes on a JSON request —
  an unrouted `/api/admin` path, a malformed JSON body, a missing required
  parameter, a failure above the gateway plug.

  Every machine path is marked JSON before anything can fail
  (the `IxwayWeb.MachineApi` plug), so this is what those clients receive in
  place of an HTML page. It answers in the shape the path's client parses,
  through `IxwayWeb.MachineApi.error_body/3` (ADR-0136): ixway's own surfaces
  get `IxwayWeb.ErrorEnvelope`, and a provider-dialect path gets its vendor's
  envelope. Phoenix's default `{"errors": {"detail": "Not Found"}}` was
  neither.

  Here the status comes first — Phoenix picked it from the exception — so the
  type is `IxwayWeb.ErrorEnvelope.type_for_status/1`'s, which is always a
  type the envelope's table answers under that same status.
  """

  alias IxwayWeb.{ErrorEnvelope, MachineApi}

  @doc "Renders `<status>.json` for the exception in `assigns`."
  @spec render(template :: String.t(), assigns :: map()) :: map()
  def render(template, assigns) do
    status = Map.get_lazy(assigns, :status, fn -> status_from(template) end)
    message = message(Map.get(assigns, :reason), status)

    case assigns do
      %{conn: %Plug.Conn{request_path: path}} ->
        MachineApi.error_body(path, status, message)

      _no_conn ->
        ErrorEnvelope.body(ErrorEnvelope.type_for_status(status), message)
    end
  end

  # The exceptions a client can cause get a sentence that names the cause;
  # anything else is described by its status alone. None of them echoes the
  # exception's own text, which can carry the request's parameters.
  defp message(%Phoenix.Router.NoRouteError{conn: conn}, _status),
    do:
      "Nothing is served at #{conn.method} #{conn.request_path}. " <>
        "Check the path against the API reference."

  defp message(%Plug.Parsers.ParseError{}, _status),
    do:
      "The request body is not valid JSON. Send a JSON object with the fields this endpoint documents."

  # Phoenix answers an action no clause can bind with a 400, so this is a
  # `malformed_request`: the body was not the shape the endpoint reads, and
  # none of its own validation ran.
  defp message(%Phoenix.ActionClauseError{}, _status),
    do:
      "The request does not have the shape this endpoint reads: it is missing a required " <>
        "field, or one has the wrong type. Check it against the API reference and send it again."

  defp message(%Plug.Parsers.UnsupportedMediaTypeError{}, _status),
    do: "Send the request body as application/json."

  defp message(_reason, status), do: ErrorEnvelope.message_for_status(status)

  defp status_from(template) do
    case Integer.parse(template) do
      {status, _format} -> status
      :error -> 500
    end
  end
end
