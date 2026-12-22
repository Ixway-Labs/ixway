defmodule Ixway.Observe.Extract.Topics do
  @moduledoc """
  What labeled work was about: the products, companies, codebases, files and
  documents a turn or session concerned, as the labeler named them.

  Topics are descriptive metadata beside the label, never a project: a session
  that compares two gateways is about both, and belongs to neither. They are
  content-class distillations like keywords, under the same retention. Values
  normalize rather than reject: non-strings and blanks drop, home directories
  are scrubbed, case variants collapse to their first spelling.
  """

  alias Ixway.Observe.Outputs.Parsers

  @max_chars 80

  @doc "Normalize model output to at most `limit` distinct topics."
  @spec normalize(value :: term(), limit :: pos_integer()) :: [String.t()]
  def normalize(value, limit) when is_list(value) do
    value
    |> Enum.flat_map(&clean/1)
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(limit)
  end

  def normalize(_value, _limit), do: []

  @doc "Union topics across labels, first spelling winning, bounded."
  @spec merge(lists :: [[String.t()] | nil], limit :: pos_integer()) :: [String.t()]
  def merge(lists, limit), do: lists |> Enum.flat_map(&List.wrap/1) |> normalize(limit)

  defp clean(topic) when is_binary(topic) do
    topic =
      topic
      |> Parsers.scrub()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()
      |> String.slice(0, @max_chars)

    if topic == "", do: [], else: [topic]
  end

  defp clean(_topic), do: []
end
