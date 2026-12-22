defmodule Ixway.Egress.HopHeaders do
  @moduledoc false

  @doc "Removes Connection and all the hop-local field names it nominates."
  @spec strip_connection_fields([{binary(), binary()}]) :: [{binary(), binary()}]
  def strip_connection_fields(headers) do
    nominated =
      Enum.reduce(headers, MapSet.new(["connection"]), fn {name, value}, names ->
        if String.downcase(name, :ascii) == "connection" do
          value
          |> String.downcase(:ascii)
          |> String.split(",")
          |> Enum.reduce(names, &MapSet.put(&2, String.trim(&1)))
        else
          names
        end
      end)

    Enum.reject(headers, fn {name, _} ->
      MapSet.member?(nominated, String.downcase(name, :ascii))
    end)
  end
end
