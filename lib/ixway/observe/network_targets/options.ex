defmodule Ixway.Observe.NetworkTargets.Options do
  @moduledoc """
  Reads a command's arguments the way getopt would: which words are
  positional, and which values options took.

  A spec names the long options (`--header`) and the short letters (`H`)
  that take a value; everything else starting with `-` is a flag. Short
  flags cluster (`-sSLo out`), a short value may be attached (`-p2222`,
  `-oPort=22`), a long one may use `=` (`--host=db`), and `--` ends the
  options.
  """

  @typedoc "Long options and short letters that take a value."
  @type spec :: %{long: [String.t()], short: String.t()}

  @typedoc "Positional words in order, and each option's values in order."
  @type parsed :: %{positional: [String.t()], values: %{String.t() => [String.t()]}}

  @doc "Parses `args` against `spec`."
  @spec parse(args :: [String.t()], spec :: spec()) :: parsed()
  def parse(args, spec) do
    %{positional: positional, values: values} = walk(args, spec, %{positional: [], values: %{}})

    %{
      positional: Enum.reverse(positional),
      values: Map.new(values, fn {k, v} -> {k, Enum.reverse(v)} end)
    }
  end

  @doc "The last value an option took under any of its spellings, or nil."
  @spec value(parsed :: parsed(), names :: [String.t()]) :: String.t() | nil
  def value(%{values: values}, names) do
    names |> Enum.flat_map(&Map.get(values, &1, [])) |> List.last()
  end

  @doc "Every value an option took under any of its spellings."
  @spec values(parsed :: parsed(), names :: [String.t()]) :: [String.t()]
  def values(%{values: values}, names), do: Enum.flat_map(names, &Map.get(values, &1, []))

  @doc "True when a flag was given under any of its spellings, alone or clustered."
  @spec flag?(args :: [String.t()], long :: [String.t()], letter :: String.t() | nil) :: boolean()
  def flag?(args, long, letter) do
    Enum.any?(args, fn arg ->
      arg in long or (is_binary(letter) and short_cluster?(arg) and String.contains?(arg, letter))
    end)
  end

  defp short_cluster?("--" <> _long), do: false
  defp short_cluster?("-" <> letters), do: letters != ""
  defp short_cluster?(_word), do: false

  defp walk([], _spec, acc), do: acc

  defp walk(["--" | rest], _spec, acc),
    do: %{acc | positional: Enum.reverse(rest, acc.positional)}

  defp walk(["-" | rest], spec, acc), do: walk(rest, spec, positional(acc, "-"))
  defp walk(["--" <> long | rest], spec, acc), do: long(long, rest, spec, acc)
  defp walk(["-" <> short | rest], spec, acc), do: short(short, rest, spec, acc)
  defp walk([word | rest], spec, acc), do: walk(rest, spec, positional(acc, word))

  defp long(long, rest, spec, acc) do
    case String.split(long, "=", parts: 2) do
      [name, value] -> walk(rest, spec, put(acc, "--" <> name, value))
      [name] -> long_value("--" <> name, rest, spec, acc)
    end
  end

  defp long_value(name, [value | rest], spec, acc) do
    if name in spec.long,
      do: walk(rest, spec, put(acc, name, value)),
      else: walk([value | rest], spec, acc)
  end

  defp long_value(_name, [], _spec, acc), do: acc

  defp short(<<letter::utf8, attached::binary>>, rest, spec, acc) do
    flag = "-" <> <<letter::utf8>>

    cond do
      not String.contains?(spec.short, <<letter::utf8>>) and attached == "" ->
        walk(rest, spec, acc)

      not String.contains?(spec.short, <<letter::utf8>>) ->
        short(attached, rest, spec, acc)

      attached != "" ->
        walk(rest, spec, put(acc, flag, attached))

      true ->
        short_value(flag, rest, spec, acc)
    end
  end

  defp short(_other, rest, spec, acc), do: walk(rest, spec, acc)

  defp short_value(flag, [value | rest], spec, acc), do: walk(rest, spec, put(acc, flag, value))
  defp short_value(_flag, [], _spec, acc), do: acc

  defp positional(acc, word), do: %{acc | positional: [word | acc.positional]}

  defp put(acc, name, value),
    do: %{acc | values: Map.update(acc.values, name, [value], &[value | &1])}
end
