defmodule Ixway.ShapeTestFamily do
  @moduledoc """
  A deterministic, shrinking `Ixway.Shape.Family` for tests: collapses runs
  of two or more spaces inside string-form `tool_result` content.

  Not a real compressor — it exists so the shaping stage can be exercised
  before any lossless family ships, with a transform whose effect on bytes
  is obvious and whose purity is trivially true. String-form only, so tests
  can also assert that array-form content passes through it untouched.
  """

  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :test_squeeze

  @impl true
  def applicable?(value, :string) when is_binary(value), do: String.contains?(value, "  ")
  def applicable?(_value, _kind), do: false

  @impl true
  def shape(value, :string), do: {:ok, String.replace(value, ~r/ {2,}/, " ")}
  def shape(_value, _kind), do: :skip
end
