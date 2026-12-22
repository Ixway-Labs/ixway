defmodule IxwayWeb.SettingsReferenceTextTest do
  @moduledoc """
  The settings reference as the published docs carry it
  (`mix ixway.docs.reference`): every declared setting once, in a table ExDoc
  renders, linking the section that explains it.
  """

  use ExUnit.Case, async: true

  alias Ixway.Docs
  alias Ixway.Docs.SettingsReference
  alias IxwayWeb.SettingsReferenceText, as: Text

  setup_all do
    %{rows: SettingsReference.rows(Docs.catalog(), false)}
  end

  describe "markdown/2" do
    test "keeps the page's prose and gives every setting one table row", %{rows: rows} do
      markdown = Text.markdown("# Settings reference\n\nIntro.\n", rows)

      assert String.starts_with?(markdown, "# Settings reference\n\nIntro.\n\n")

      for row <- rows do
        assert [_one] = Regex.scan(~r/^\| \*\*.*\*\* `#{Regex.escape(row.key)}` \|/m, markdown)
      end
    end

    test "groups rows under one table per settings group", %{rows: rows} do
      markdown = Text.markdown("# Settings reference\n", rows)
      groups = rows |> Enum.map(& &1.group_label) |> Enum.uniq()

      assert length(Regex.scan(~r/^## /m, markdown)) == length(groups)
      assert length(Regex.scan(~r/^\|---\|/m, markdown)) == length(groups)
    end

    # Earmark escapes HTML inside a table cell, and a newline ends the row.
    test "a cell is one line of Markdown, never HTML", %{rows: rows} do
      table_rows =
        "# Settings reference\n"
        |> Text.markdown(rows)
        |> String.split("\n")
        |> Enum.filter(&String.starts_with?(&1, "| **"))

      assert length(table_rows) == length(rows)
      refute Enum.any?(table_rows, &(&1 =~ ~r/<(span|br|a)\b/))
    end

    test "links a setting's section by its published page and anchor", %{rows: rows} do
      row = Enum.find(rows, &(&1.section != nil))
      %{page: slug, anchor: anchor} = Docs.section(row.section)

      assert Text.markdown("# Settings reference\n", [row]) =~ "](#{slug}.html##{anchor})"
    end
  end

  test "environment_markdown/2 lists each variable that sets a setting once", %{rows: rows} do
    markdown = Text.environment_markdown("# Environment variables\n", rows)
    with_env = Enum.filter(rows, & &1.env)

    assert with_env != []

    for row <- with_env do
      assert [_one] = Regex.scan(~r/^\| `#{Regex.escape(row.env)}` \|/m, markdown)
    end

    refute markdown =~ "| `nil` |"
  end

  test "default/1 says what the code declares" do
    assert Text.default({:value, nil}) == "unset"
    assert Text.default({:value, 12}) == "12"
    assert Text.default({:value, %{"a" => 1}}) == ~s({"a":1})
    assert Text.default({:boot, nil}) == "set at boot"
    assert Text.default({:schedulers, 2}) == "schedulers ÷ 2, at least 1"
  end
end
