defmodule IxwayWeb.Dev.DesignCards do
  @moduledoc """
  Reads the design system's component cards from `design/telemetry/components/`.

  Dev-only support for `IxwayWeb.Dev.DesignCatalogLive` and
  `IxwayWeb.Dev.DesignPreviewController`; nothing on the request path uses it.

  The directory is resolved from this source file's own location rather than
  from `File.cwd!/0` or `Application.app_dir/1`, so it is right whichever
  directory a task or the server was started from. It does not exist in a
  release, which is why the routes that read it are `dev_routes` only.
  """

  @dir Path.expand("../../../design/telemetry/components", __DIR__)

  @typedoc "One card: its directory name, group, preview height/width and README facts."
  @type card :: %{
          name: String.t(),
          group: String.t(),
          height: pos_integer(),
          width: pos_integer() | nil,
          intro: String.t() | nil,
          in_ixway: String.t() | nil
        }

  @doc "The components directory."
  @spec dir() :: Path.t()
  def dir, do: @dir

  @doc "The names of every directory holding a `preview.html`, sorted."
  @spec names() :: [String.t()]
  def names do
    case File.ls(@dir) do
      {:ok, entries} -> entries |> Enum.filter(&File.regular?(preview_path(&1))) |> Enum.sort()
      {:error, _reason} -> []
    end
  end

  @doc """
  The path of a card's preview, or `:error` when `name` is not one of `names/0`.

  The name is compared against the directory listing and never joined from
  the caller's string unless it matched, so `../README.md` cannot resolve.
  """
  @spec fetch_preview(name :: term()) :: {:ok, Path.t()} | :error
  def fetch_preview(name) when is_binary(name) do
    case Enum.find(names(), &(&1 == name)) do
      nil -> :error
      known -> {:ok, preview_path(known)}
    end
  end

  def fetch_preview(_name), do: :error

  @doc "Every card, with the facts the catalog shows."
  @spec all() :: [card()]
  def all, do: Enum.map(names(), &card/1)

  defp card(name) do
    [header | _body] = name |> preview_path() |> read() |> String.split("\n", parts: 2)
    readme = read(Path.join([@dir, name, "README.md"]))

    %{
      name: name,
      group: attr(header, ~r/group="([^"]*)"/) || "Other",
      height: header |> attr(~r/height=(\d+)/) |> to_int(240),
      width: header |> attr(~r/width=(\d+)/) |> to_int(nil),
      intro: readme |> String.split(~r/\n\s*\n/, parts: 2) |> hd() |> blank_to_nil(),
      in_ixway: attr(readme, ~r/\*\*In ixway:\*\*\s*(.+)/)
    }
  end

  defp preview_path(name), do: Path.join([@dir, name, "preview.html"])

  # `path` is built from a directory listing and a literal file name.
  # sobelow_skip ["Traversal.FileModule"]
  defp read(path) do
    case File.read(path) do
      {:ok, text} -> text
      {:error, _reason} -> ""
    end
  end

  defp attr(text, regex) do
    case Regex.run(regex, text) do
      [_whole, value] -> String.trim(value)
      nil -> nil
    end
  end

  defp to_int(nil, default), do: default
  defp to_int(text, _default), do: String.to_integer(text)

  defp blank_to_nil(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
