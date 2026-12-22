defmodule Ixway.Shape.Marker do
  @moduledoc """
  The marker a lossy family leaves where bytes were: the handle the model
  redeems through `ixway_retrieve` for the exact original.

  `ixr-` and the first 24 hex characters of `sha256(original)` — Headroom's
  CCR key width. Content-addressed on purpose: a marker is a pure function
  of the bytes it stands for, so the same block mints the same marker on
  every turn and every node, which is what lets a lossy replacement stay
  byte-identical across a session (the prompt-cache rule) and lets the
  verdict memo hold it. It never encodes the node, the key, the session or
  the time; any of those would make the shaped bytes vary by where or when
  they were shaped.

  The operator-facing contract is the Configuration guide's "Retrieving
  folded originals" section.
  """

  @prefix "ixr-"
  @hex 24
  @pattern ~r/ixr-[0-9a-f]{24}/

  @typedoc "A marker: `ixr-` plus 24 lowercase hex characters."
  @type id :: String.t()

  @doc "The marker for these bytes."
  @spec id(original :: binary()) :: id()
  def id(original) when is_binary(original) do
    @prefix <>
      (:crypto.hash(:sha256, original) |> Base.encode16(case: :lower) |> binary_part(0, @hex))
  end

  @doc "Whether `marker` is the marker for `original` — the identity check the shaping stage runs."
  @spec identifies?(marker :: term(), original :: binary()) :: boolean()
  def identifies?(marker, original) when is_binary(marker) and is_binary(original),
    do: marker == id(original)

  def identifies?(_marker, _original), do: false

  @doc "Whether `value` is exactly one well-formed marker."
  @spec id?(value :: term()) :: boolean()
  def id?(<<@prefix, hex::binary-size(@hex)>>), do: lowercase_hex?(hex)
  def id?(_value), do: false

  defp lowercase_hex?(<<>>), do: true

  defp lowercase_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f,
    do: lowercase_hex?(rest)

  defp lowercase_hex?(_), do: false

  @doc "Every distinct marker in `text`, in order of first appearance."
  @spec scan(text :: binary()) :: [id()]
  def scan(text) when is_binary(text) do
    @pattern |> Regex.scan(text) |> List.flatten() |> Enum.uniq()
  end

  @doc "Whether `text` carries any marker at all — what stops a family shaping an already-shaped block."
  @spec marked?(text :: binary()) :: boolean()
  def marked?(text) when is_binary(text), do: Regex.match?(@pattern, text)

  @doc """
  The notice a family embeds: how much was kept, out of what, and how to
  get the rest. One line, ASCII, carrying the tool's name so a model that
  has the gateway registered as an MCP server knows what to call.
  """
  @spec notice(kept :: non_neg_integer(), total :: non_neg_integer(), unit :: String.t(), id()) ::
          String.t()
  def notice(kept, total, unit, marker) when is_integer(kept) and is_integer(total) do
    "[ixway: kept #{kept} of #{total} #{unit}; the full output is available through " <>
      "the ixway_retrieve tool, marker #{marker}]"
  end
end
