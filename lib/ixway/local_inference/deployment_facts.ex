defmodule Ixway.LocalInference.DeploymentFacts do
  @moduledoc """
  A bounded, provenance-preserving projection of read-only engine discovery.
  A reported artifact digest is not an engine build or an exclusivity assertion.
  Missing metadata stays unknown. Raw templates and model tensors never enter
  a Configure draft or observation record.
  """
  alias Ixway.Gateway.Qualification.Contract

  @doc "Projects the reported tag, model details and engine version into bounded discovery facts."
  @spec ollama(map(), map(), map()) :: map()
  def ollama(tag, show, version) do
    info = if is_map(show["model_info"]), do: show["model_info"], else: %{}
    details = if is_map(show["details"]), do: show["details"], else: %{}

    context =
      Enum.find_value(info, fn {key, value} ->
        if is_binary(key) and String.ends_with?(key, ".context_length") and
             is_integer(value) and value > 0, do: value
      end)

    %{
      "artifact" => fact(tag["digest"]),
      "quantization" => fact(details["quantization_level"]),
      "template" => hashed_fact(show["template"]),
      "engine_version" => fact(version["version"]),
      "model_context_limit" => fact(context),
      "serving_context" => fact(nil),
      "engine_build" => fact(nil),
      "tokenizer" => fact(nil),
      "parser" => fact(nil),
      "adapter" => fact(nil)
    }
  end

  @doc "Returns an observation with no reported engine or model details."
  @spec unknown() :: map()
  def unknown, do: ollama(%{}, %{}, %{})

  @doc "Digests the observed facts so later reviews can detect changes."
  @spec fingerprint(map()) :: String.t()
  def fingerprint(facts), do: Contract.digest(facts)

  defp hashed_fact(value) when is_binary(value) and byte_size(value) in 1..524_288,
    do: fact(:crypto.hash(:sha256, value) |> Base.encode16(case: :lower))

  defp hashed_fact(_), do: fact(nil)

  defp fact(value) when is_binary(value) and byte_size(value) in 1..512,
    do: %{"value" => value, "provenance" => "detected"}

  defp fact(value) when is_integer(value) and value in 1..10_000_000,
    do: %{"value" => value, "provenance" => "detected"}

  defp fact(_), do: %{"value" => nil, "provenance" => "unknown"}
end
