defmodule Ixway.LossyTestFamily do
  @moduledoc """
  A deterministic lossy `Ixway.Shape.Family` for tests: keeps the first line
  of string-form `tool_result` content and replaces the rest with a marker
  notice, returning the dropped text as the original the marker redeems.

  It exercises the lossy contract end to end — the three-tuple return, the
  marker identity, the originals store — with a transform whose output is
  obvious. Two process-dictionary knobs let a test make it misbehave: `:bad`
  forges a marker that is not the hash of the original, and `:unmarked`
  returns a replacement that carries no marker at all. Both must be rejected
  by `Ixway.Shape`, with the client's bytes forwarded.
  """

  @behaviour Ixway.Shape.Family

  alias Ixway.Shape.Marker

  @impl true
  def family, do: :test_lossy

  @impl true
  def lossy?, do: true

  @impl true
  def applicable?(value, :string) when is_binary(value), do: String.contains?(value, "\n")
  def applicable?(_value, _kind), do: false

  @impl true
  def shape(value, :string) do
    [first, rest] = String.split(value, "\n", parts: 2)

    marker =
      if misbehave() == :bad, do: "ixr-" <> String.duplicate("0", 24), else: Marker.id(rest)

    replacement =
      if misbehave() == :unmarked,
        do: first <> "\n[rest omitted]",
        else: first <> "\n" <> Marker.notice(1, 2, "parts", marker)

    {:ok, replacement, [{marker, rest}]}
  end

  def shape(_value, _kind), do: :skip

  @doc "Makes the family forge its marker (`:bad`) or omit it (`:unmarked`) for this process."
  @spec misbehave(:bad | :unmarked | nil) :: :ok
  def misbehave(mode), do: :persistent_term.put({__MODULE__, :misbehave}, mode)

  defp misbehave, do: :persistent_term.get({__MODULE__, :misbehave}, nil)
end
