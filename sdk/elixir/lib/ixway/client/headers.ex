defmodule Ixway.Client.Headers do
  @moduledoc false

  @doc "Returns the first binary value for a case-insensitive response header, or nil."
  @spec get(Req.Response.t() | map() | [{term(), term()}], String.t()) :: String.t() | nil
  def get(%Req.Response{headers: headers}, name), do: get(headers, name)
  def get(%{headers: headers}, name), do: get(headers, name)

  def get(headers, name) when is_map(headers) do
    wanted = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(to_string(key)) == wanted, do: first(value)
    end)
  end

  def get(headers, name) when is_list(headers) do
    wanted = String.downcase(name)

    Enum.find_value(headers, fn
      {key, value} ->
        if String.downcase(to_string(key)) == wanted, do: first(value)

      _other ->
        nil
    end)
  end

  def get(_headers, _name), do: nil

  defp first([value | _rest]) when is_binary(value), do: value
  defp first(value) when is_binary(value), do: value
  defp first(_value), do: nil
end
