defmodule Ixway.Egress.ProviderFailure do
  @moduledoc """
  Provider-owned failure signals, never a classifier of generated prose.

  A generic 401/403 is not a safety refusal. Successful, buffered responses
  can explicitly refuse through Anthropic's stop reason, Chat's refusal or
  content-filter fields, or Responses refusal parts. Streamed content is
  never replayed on the strength of a later finish reason.
  """

  @safety_codes ~w(cyber_policy content_filter content_policy_violation safety_error ResponsibleAIPolicyViolation)
  @capacity_statuses [404, 429, 500, 502, 503, 504, 529]

  @doc "Identifies a provider refusal or capacity signal eligible for fallback review."
  @spec trigger(result :: map()) :: :safety | :capacity | nil
  def trigger(%{error: :safety_refusal}), do: :safety

  def trigger(%{http_status: status, body: body}) when status in [400, 403] do
    if safety_refusal?(body), do: :safety
  end

  def trigger(%{http_status: status}) when status in @capacity_statuses, do: :capacity
  def trigger(_result), do: nil

  @doc "Checks structured provider refusal fields without interpreting generated text."
  @spec safety_refusal?(body :: binary() | map() | nil) :: boolean()
  def safety_refusal?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, value} -> safety_refusal?(value)
      _ -> false
    end
  end

  def safety_refusal?(%{"error" => %{} = error}),
    do: error["code"] in @safety_codes or error["type"] in @safety_codes

  def safety_refusal?(%{"stop_reason" => "refusal"}), do: true

  def safety_refusal?(%{"choices" => choices}) when is_list(choices) and choices != [] do
    Enum.all?(choices, fn
      %{"finish_reason" => "content_filter"} -> true
      %{"message" => %{"refusal" => text}} when is_binary(text) and text != "" -> true
      _ -> false
    end)
  end

  def safety_refusal?(%{"output" => output}) when is_list(output) and output != [] do
    Enum.all?(output, fn
      %{"type" => type} -> type in ["message", "reasoning"]
      _ -> false
    end) and
      Enum.any?(output, fn
        %{"type" => "message", "content" => content} when is_list(content) ->
          Enum.any?(content, &match?(%{"type" => "refusal"}, &1))

        _ ->
          false
      end)
  end

  def safety_refusal?(_body), do: false
end
