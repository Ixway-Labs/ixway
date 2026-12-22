defmodule Ixway.Observe.Coerce do
  @moduledoc """
  Shared coercions for values coming back from schemaless SQL.

  A `sum` lands as `Decimal`, integer, or `nil` depending on the column and
  the driver path, and three modules had grown identical private copies of
  the same three-clause coercion. The hour bucket lives here for the same
  reason: `Overview`'s incremental fold and `Ledger`'s reconciling query must
  put a timestamp in the same bucket, which means one definition.
  """

  @doc "Sum-shaped SQL results: `Decimal`, integer, or `nil` (as 0) to integer."
  @spec to_integer(value :: Decimal.t() | integer() | nil) :: integer()
  def to_integer(%Decimal{} = value), do: Decimal.to_integer(value)
  def to_integer(value) when is_integer(value), do: value
  def to_integer(nil), do: 0

  @doc "The top of the hour containing `at`."
  @spec beginning_of_hour(at :: DateTime.t()) :: DateTime.t()
  def beginning_of_hour(%DateTime{} = at),
    do: %{DateTime.truncate(at, :second) | minute: 0, second: 0, microsecond: {0, 0}}
end
