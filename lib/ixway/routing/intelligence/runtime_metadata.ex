defmodule Ixway.Routing.Intelligence.RuntimeMetadata do
  @moduledoc "Bounded approved runtime identity/timing metadata; never raw response bodies or error prose."
  @fields ~w(model_id revision model_sha256 dtype numerics engine accelerator device queue_ms compute_ms head representation)
  @representation ~w(model_sha256 layer dimension normalized modality)
  @codes ~w(invalid_api_key systemone_deadline_exceeded systemone_unavailable systemone_unresolved invalid_runtime_response response_too_large overloaded unavailable invalid_question max_length_exceeded scan_budget_exceeded invalid_model_output)
  @reasons ~w(deadline model_unavailable scan_budget model_output question_tokens require_full_input input_malformed question_malformed type_unsupported)
  @doc "Validates the bounded runtime metadata allowed on a judgment."
  @spec project(term()) :: {:ok, map() | nil} | {:error, atom()}
  def project(nil), do: {:ok, nil}

  def project(meta) when is_map(meta) do
    value = Map.take(meta, @fields)

    value =
      if is_map(value["representation"]),
        do: Map.put(value, "representation", Map.take(value["representation"], @representation)),
        else: value

    if :erlang.external_size(value) <= 8192 and Enum.all?(value, &valid_field?/1),
      do: {:ok, value},
      else: {:error, :invalid_runtime_metadata}
  end

  def project(_), do: {:error, :invalid_runtime_metadata}

  defp valid_field?({"representation", value}) when is_map(value),
    do: Enum.all?(value, fn {_, v} -> scalar?(v) end)

  defp valid_field?({_, value}), do: scalar?(value)
  defp scalar?(v) when is_binary(v), do: byte_size(v) <= 512
  defp scalar?(v) when is_number(v), do: v >= 0 and v <= 1.0e15
  defp scalar?(v), do: v in [nil, true, false]

  @doc "Builds a failure record from the error type and permitted runtime fields."
  @spec error(term(), term()) :: map()
  def error(type, response) do
    item = if is_map(response), do: Map.get(response, "error", %{}), else: %{}
    item = if is_map(item), do: item, else: %{}

    %{
      runtime_code: if(item["code"] in @codes, do: item["code"]),
      runtime_reason: if(item["reason"] in @reasons, do: item["reason"]),
      type: type
    }
  end
end
