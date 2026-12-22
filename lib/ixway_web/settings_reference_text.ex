defmodule IxwayWeb.SettingsReferenceText do
  @moduledoc """
  How a settings-reference row (`Ixway.Docs.SettingsReference.rows/2`) reads,
  shared by the in-app page (`IxwayWeb.DocsLive`) and the published docs
  (`mix ixway.docs.reference`), so the two say the same thing.

  The Markdown forms are for ExDoc. They link a row's explaining section by
  its page's published file name (`<slug>.html#<id>`), which is how ExDoc
  names the configuration guide's pages.
  """

  alias Ixway.Docs
  alias Ixway.Docs.SettingsReference
  alias IxwayWeb.Controls

  @doc "The control, its unit, bounds and options, as one line."
  @spec control(row :: SettingsReference.row()) :: String.t()
  def control(%{control: control} = row) do
    [
      control.control |> Atom.to_string() |> String.replace("_", " "),
      control[:unit],
      Controls.bounds_text(control),
      options(row)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp options(%{control: %{control: control}, options: options})
       when control in [:segmented, :select, :picker] and options != [],
       do: Enum.join(options, " / ")

  defp options(_row), do: nil

  @doc "The declared default, never an installation's value."
  @typedoc "A row's `default`, as `Ixway.Docs.SettingsReference.rows/2` declares it."
  @type default ::
          {:value, term()}
          | {:boot, term()}
          | {:schedulers, pos_integer()}
          | :batch_provider_available

  @spec default(default :: default()) :: String.t()
  def default(:batch_provider_available), do: "on for supported batch providers"
  def default({:value, nil}), do: "unset"
  def default({:value, value}), do: format(value)
  def default({:boot, nil}), do: "set at boot"
  def default({:boot, value}), do: "#{format(value)}, unless boot config sets it"
  def default({:schedulers, divisor}), do: "schedulers ÷ #{divisor}, at least 1"

  defp format(value) when is_binary(value), do: value
  defp format(value) when is_map(value) or is_list(value), do: Jason.encode!(value)
  defp format(value), do: to_string(value)

  @doc "Who sets the value on a managed installation."
  @spec owner(owner :: :customer | :deployment | :unclassified) :: String.t()
  def owner(:customer), do: "your organization"
  def owner(:deployment), do: "your host"
  def owner(_unclassified), do: "—"

  @doc "When a change takes effect."
  @spec applies(apply :: atom()) :: String.t()
  def applies(:restart), do: "after restart"
  def applies(_live), do: "live"

  @doc "`Page › Section` for a section id, or the id when the guide has no such section."
  @spec section_title(id :: String.t()) :: String.t()
  def section_title(id) do
    case Docs.section(id) do
      %{title: title, page: slug} -> "#{Docs.page(slug).title} › #{title}"
      nil -> id
    end
  end

  @doc """
  The settings reference as Markdown: `page_source` (the guide's
  `settings-reference.md`) followed by one table per settings group.
  """
  @spec markdown(page_source :: String.t(), rows :: [SettingsReference.row()]) :: String.t()
  def markdown(page_source, rows) do
    groups =
      rows
      |> Enum.group_by(& &1.group_label)
      |> Enum.sort_by(fn {label, _rows} -> label end)
      |> Enum.map_join("\n", fn {label, group} -> group_table(label, group) end)

    String.trim_trailing(page_source) <>
      "\n\n#{length(rows)} settings, grouped as on their Settings page.\n\n" <> groups
  end

  # A `##` per group so ExDoc lists the groups in its sidebar. Three columns:
  # the effect needs the width; default, variable and timing are short.
  defp group_table(label, rows) do
    header = """
    ## #{escape(label)}

    | Setting | What it does | Default, variable, applies |
    |---|---|---|
    """

    header <> Enum.map_join(rows, "\n", &row/1) <> "\n"
  end

  defp row(row) do
    # Earmark escapes HTML inside table cells, so a cell is Markdown only.
    effect =
      [
        escape(row.description),
        row.note && "*#{escape(row.note)}*",
        row.section &&
          "See [#{escape(section_title(row.section))}](#{section_link(row.section)})."
      ]
      |> Enum.reject(&(&1 in [nil, false]))
      |> Enum.join(" ")

    details =
      Enum.join(
        ["`#{escape(default(row.default))}`", row.env && "`#{row.env}`", applies(row.apply)]
        |> Enum.reject(&(&1 in [nil, false])),
        " · "
      )

    "| **#{escape(row.label)}** `#{row.key}` | #{effect} | #{details} |"
  end

  @doc """
  The environment variables that set a setting, as Markdown: `intro`, then
  one row per variable.
  """
  @spec environment_markdown(intro :: String.t(), rows :: [SettingsReference.row()]) :: String.t()
  def environment_markdown(intro, rows) do
    table =
      rows
      |> Enum.filter(& &1.env)
      |> Enum.sort_by(& &1.env)
      |> Enum.map_join("\n", fn row ->
        "| `#{row.env}` | #{escape(row.label)} (`#{row.key}`) | " <>
          "`#{escape(default(row.default))}` | #{applies(row.apply)} |"
      end)

    String.trim_trailing(intro) <>
      "\n\n| Variable | Setting | Default | Applies |\n|---|---|---|---|\n" <> table <> "\n"
  end

  defp section_link(id) do
    case Docs.section(id) do
      %{page: slug, anchor: anchor} -> "#{slug}.html##{anchor}"
      nil -> "##{id}"
    end
  end

  defp escape(nil), do: ""

  defp escape(text) do
    text
    |> to_string()
    |> String.replace("|", "\\|")
    |> String.replace("\n", " ")
  end
end
