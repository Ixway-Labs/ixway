defmodule Ixway.Routing.Config do
  @moduledoc "Validation for operator-declared economic profiles and dispatch capacity."

  alias Ixway.Security.CredentialEnv

  @doc "Checks the row limit, keys and values for a routing configuration section."
  @spec validate(map(), :profiles | :dispatch | :tariffs | :native_batches) ::
          {:ok, map()} | {:error, :invalid_value}
  def validate(value, kind) when is_map(value) and map_size(value) <= 256 do
    valid = Enum.all?(value, fn {key, row} -> is_binary(key) and valid_row?(row, kind) end)
    if valid, do: {:ok, value}, else: {:error, :invalid_value}
  end

  def validate(_value, _kind), do: {:error, :invalid_value}

  defp valid_row?(row, :profiles) when is_map(row) do
    Map.keys(row) -- ~w(ttft_ms output_tps marginal_usd_per_second source_ref) == [] and
      number?(row["ttft_ms"], 0, 3_600_000) and
      number?(row["output_tps"], 0.001, 1_000_000) and
      (is_nil(row["marginal_usd_per_second"]) or
         number?(row["marginal_usd_per_second"], 0, 1_000)) and
      is_binary(row["source_ref"]) and byte_size(row["source_ref"]) in 1..512
  end

  defp valid_row?(row, :dispatch) when is_map(row) do
    limit = row["limit"]
    reserved = Map.get(row, "foreground_reserved", 0)

    Map.keys(row) --
      ~w(limit foreground_reserved queue_limit wait_ms batch_wait_ms aging_ms node_limits dynamic) ==
      [] and
      integer?(limit, 1, 100_000) and integer?(reserved, 0, limit - 1) and
      integer?(Map.get(row, "queue_limit", 128), 1, 10_000) and
      integer?(Map.get(row, "wait_ms", 1_000), 0, 60_000) and
      integer?(Map.get(row, "batch_wait_ms", 30_000), 0, 60_000) and
      integer?(Map.get(row, "aging_ms", 10_000), 1, 60_000) and
      valid_allocation?(row, limit)
  end

  defp valid_row?(row, :tariffs) when is_map(row) do
    Map.keys(row) -- ~w(url adapter backend models freshness_seconds token_env) == [] and
      valid_url?(row["url"]) and
      row["adapter"] in ["windows", "weekly", "openrouter", "litellm"] and
      string?(row["backend"], 128) and valid_models?(row["models"]) and
      integer?(Map.get(row, "freshness_seconds", 3600), 300, 86_400) and
      valid_token_env?(row["token_env"])
  end

  defp valid_row?(row, :native_batches) when is_map(row) do
    Map.keys(row) -- ~w(adapter price_multiplier source_ref) == [] and
      row["adapter"] in ~w(anthropic openai) and
      number?(row["price_multiplier"], 0, 1) and string?(row["source_ref"], 512)
  end

  defp valid_row?(_row, _kind), do: false

  defp valid_allocation?(row, limit) do
    nodes = Map.get(row, "node_limits", %{})
    dynamic = Map.get(row, "dynamic", false)
    valid_nodes?(nodes, limit) and dynamic in [true, false] and (dynamic != true or nodes == %{})
  end

  defp valid_url?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, uri} ->
        uri.scheme == "https" and string?(uri.host, 253) and uri.userinfo == nil and
          uri.query == nil and uri.fragment == nil

      _ ->
        false
    end
  end

  defp valid_url?(_), do: false

  defp valid_models?(models) when is_map(models) and map_size(models) in 1..256 do
    Enum.all?(models, fn {local, remote} ->
      string?(local, 256) and not String.contains?(local, "*") and string?(remote, 256)
    end)
  end

  defp valid_models?(_), do: false
  defp valid_token_env?(nil), do: true

  defp valid_token_env?(name) when is_binary(name),
    do: Regex.match?(~r/^[A-Z][A-Z0-9_]{0,127}$/, name) and CredentialEnv.allowed?(name)

  defp valid_token_env?(_), do: false
  defp string?(value, limit), do: is_binary(value) and byte_size(value) in 1..limit

  defp valid_nodes?(nodes, limit) when is_map(nodes) do
    Enum.all?(nodes, fn {name, slots} -> is_binary(name) and integer?(slots, 0, limit) end) and
      Enum.sum(Map.values(nodes)) <= limit
  end

  defp valid_nodes?(_nodes, _limit), do: false
  defp integer?(value, low, high), do: is_integer(value) and value >= low and value <= high
  defp number?(value, low, high), do: is_number(value) and value >= low and value <= high
end
