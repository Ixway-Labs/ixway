defmodule Mix.Ixway do
  @moduledoc """
  Shared helpers for the `ixway.*` Mix tasks.

  Only argument-parsing conveniences belong here — anything with runtime
  behavior lives in `lib/ixway/` where the application (and its tests) can
  reach it.
  """

  @doc """
  Parses a `--since` value as an ISO8601 datetime, or a bare date taken as
  UTC midnight. Raises a `Mix.Error` on anything else; `nil` passes through
  so callers can treat the flag as optional.

  `mix ixway.verify_chain` deliberately does not use this: its `--since` is
  documented as a timestamp only, and widening it silently would change what
  its help text promises.
  """
  @spec parse_since!(value :: String.t() | nil) :: DateTime.t() | nil
  def parse_since!(nil), do: nil

  def parse_since!(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} ->
        at

      _not_a_datetime ->
        case Date.from_iso8601(value) do
          {:ok, date} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
          _error -> Mix.raise("--since must be an ISO8601 date or datetime, got #{value}")
        end
    end
  end
end
