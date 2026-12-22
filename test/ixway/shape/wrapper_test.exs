defmodule Ixway.Shape.WrapperTest do
  @moduledoc """
  The harness-wrapper split. Claude Code appends `<system-reminder>` segments
  to tool-result content (trailing after a blank line, sometimes leading,
  sometimes several); a lossy family shapes the target between them and
  must re-emit both ends verbatim. The one property every case pins is byte
  identity: `leading <> target <> trailing == content`.
  """

  use ExUnit.Case, async: true

  alias Ixway.Shape.Wrapper

  @reminder "<system-reminder>\n<total_tokens>14965203 tokens left</total_tokens>\n</system-reminder>"
  @other "<system-reminder>\nAvailable agent types for the Agent tool:\n- claude: Catch-all\n</system-reminder>"

  defp identity!(content) do
    {leading, target, trailing} = Wrapper.split(content)
    assert leading <> target <> trailing == content
    {leading, target, trailing}
  end

  test "plain content is all target" do
    assert identity!("one\ntwo\n") == {"", "one\ntwo\n", ""}
  end

  test "a trailing reminder after a blank line is the trailing wrapper, blank line included" do
    # Whitespace before the first trailing segment belongs to the wrapper,
    # so the target ends at its last real byte.
    body = "288"
    content = body <> "\n\n" <> @reminder
    assert identity!(content) == {"", body, "\n\n" <> @reminder}
  end

  test "several trailing reminders are one trailing wrapper" do
    body = "Launching skill: claude-in-chrome"
    content = body <> "\n\n" <> @other <> "\n" <> @reminder <> "\n"
    assert identity!(content) == {"", body, "\n\n" <> @other <> "\n" <> @reminder <> "\n"}
  end

  test "a leading reminder is the leading wrapper, whitespace after it included" do
    body = "# Memory\n\nsome fact"
    content = @other <> "\n\n" <> body
    assert identity!(content) == {@other <> "\n\n", body, ""}
  end

  test "leading and trailing together leave the target between them" do
    body = "middle"
    content = @other <> "\n" <> body <> "\n\n" <> @reminder
    assert identity!(content) == {@other <> "\n", body, "\n\n" <> @reminder}
  end

  test "content that is nothing but reminders has an empty target" do
    content = @other <> "\n" <> @reminder
    {leading, target, trailing} = identity!(content)
    assert target == ""
    assert leading == content
    assert trailing == ""
  end

  test "a reminder in the middle, or an unterminated one, is target" do
    middle = "a\n" <> @reminder <> "\nb"
    assert identity!(middle) == {"", middle, ""}

    open = "a\n\n<system-reminder>\nnever closed"
    assert identity!(open) == {"", open, ""}

    # A reminder quoted inside JSON-escaped text is content, not a wrapper.
    escaped = ~s({"text":"<system-reminder>\\nhi</system-reminder>"})
    assert identity!(escaped) == {"", escaped, ""}
  end
end
