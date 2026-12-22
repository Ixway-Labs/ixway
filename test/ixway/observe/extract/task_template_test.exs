defmodule Ixway.Observe.Extract.TaskTemplateTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.TaskTemplate

  test "the parts people change between runs become slots" do
    assert TaskTemplate.key("Review PR #412") == TaskTemplate.key("Review PR #418")

    assert TaskTemplate.key("LW-4164: the export at /srv/app/reports/q3.csv is stale") ==
             "<ticket>: the export at <path> is stale"

    assert TaskTemplate.key("Re-run `mix test test/foo_test.exs` for build 4491") ==
             "re-run <code> for build <n>"

    assert TaskTemplate.key("See https://example.test/x?y=1 and mail ops@example.test") ==
             "see <url> and mail <email>"

    assert TaskTemplate.key("Revert 3f9c2ab1 and say \"done\"") == "revert <hex> and say <quoted>"
  end

  test "case and whitespace fold; different words stay different" do
    assert TaskTemplate.key("  Looks right.\n Commit it ") == "looks right. commit it"
    refute TaskTemplate.key("Looks right. Commit it") == TaskTemplate.key("Looks good. Commit it")
  end

  test "keys are bounded" do
    assert String.length(TaskTemplate.key(String.duplicate("word ", 500))) == 400
  end

  test "word_count counts whitespace-separated words" do
    assert TaskTemplate.word_count("Looks right.  Commit it\nplease") == 5
    assert TaskTemplate.word_count("") == 0
  end
end
