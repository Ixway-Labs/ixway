defmodule Ixway.Client.Error do
  @moduledoc """
  Ixway's error envelope, parsed.

  Every endpoint Ixway owns — the admin and annotation APIs, route economics,
  batches, feedback, typed inference and the OTLP receiver — answers an error
  as:

      {"error": {"type": "invalid_quote",
                 "message": "The quote token is missing, malformed, expired, ...",
                 "details": {}}}

  Branch on `type` and the HTTP status; show `message` to a person, and never
  parse it. `details` is optional structured context, such as `"fields"` for
  per-field validation.

  The provider-dialect routes (`/v1/messages`, `/v1/chat/completions`,
  `/v1/responses` and the rest) answer in their vendor's shape instead; this
  module does not read those.
  """

  @type t :: %{type: String.t(), message: String.t() | nil, details: map()}

  @doc """
  The envelope in a decoded response body, or `nil` when there is none.

  A server released before the envelope answered some errors with a bare
  code (`{"error": "not_found"}`); that is read as the type, with no message.

      iex> Ixway.Client.Error.from_body(%{"error" => %{"type" => "not_found", "message" => "No key."}})
      %{type: "not_found", message: "No key.", details: %{}}

      iex> Ixway.Client.Error.from_body(%{"error" => "unauthorized"})
      %{type: "unauthorized", message: nil, details: %{}}

      iex> Ixway.Client.Error.from_body(%{"data" => %{}})
      nil
  """
  @spec from_body(body :: term()) :: t() | nil
  def from_body(%{"error" => %{"type" => type} = error}) when is_binary(type) do
    %{
      type: type,
      message: if(is_binary(error["message"]), do: error["message"]),
      details: if(is_map(error["details"]), do: error["details"], else: %{})
    }
  end

  def from_body(%{"error" => type}) when is_binary(type),
    do: %{type: type, message: nil, details: %{}}

  def from_body(_body), do: nil
end
