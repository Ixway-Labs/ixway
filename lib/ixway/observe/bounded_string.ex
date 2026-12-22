defmodule Ixway.Observe.BoundedString do
  @moduledoc """
  The one rule for a short string the ledger stores from someone else's
  bytes: at most 255 bytes of valid UTF-8 with no control characters.

  Client assertions (`Ixway.Gateway.CaptureContext`) and provider-reported
  identifiers (ADR-0295) both pass through it, so a header and a response
  field cannot be held to different limits. A value that fails is refused
  whole, never truncated: a truncated identifier is a different identifier.
  """

  @max_bytes 255

  @doc "The byte ceiling every bounded value respects."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Whether `value` is a string the ledger may store as is."
  @spec valid?(value :: term()) :: boolean()
  def valid?(value) when is_binary(value) do
    byte_size(value) <= @max_bytes and String.valid?(value) and
      not String.match?(value, ~r/[\x00-\x1f\x7f]/)
  end

  def valid?(_value), do: false

  @doc """
  Bounds a value read from bytes Ixway did not write.

  `nil` and the empty string are absent (`:absent`); a value that fails the
  rule is `:invalid`; anything else is `{:ok, value}`.
  """
  @spec bound(value :: term()) :: {:ok, String.t()} | :absent | :invalid
  def bound(nil), do: :absent
  def bound(""), do: :absent

  def bound(value) do
    if valid?(value), do: {:ok, value}, else: :invalid
  end

  @doc "The bounded value, or nil when it is absent or invalid."
  @spec bound_or_nil(value :: term()) :: String.t() | nil
  def bound_or_nil(value) do
    case bound(value) do
      {:ok, value} -> value
      _absent_or_invalid -> nil
    end
  end
end
