defmodule Ixway.Observe.HarnessIdentityTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.{Harness, HarnessIdentity}

  test "every harness Ixway recognises has a row or an explicit none" do
    missing = Harness.names() -- HarnessIdentity.names()
    assert missing == [], "no identity row (or :none) for #{inspect(missing)}"

    for name <- Harness.names() do
      entry = HarnessIdentity.entry(name)
      assert entry == :none or is_map(entry), name
    end

    assert HarnessIdentity.entry("other") == :none
    assert HarnessIdentity.identify("other", "1.0.0") == nil
  end

  test "rows name only harnesses Ixway recognises" do
    assert HarnessIdentity.names() -- Harness.names() == []
  end

  test "a versioned package URL only for the channel the user agent's numbering follows" do
    assert %{
             purl: "pkg:npm/%40anthropic-ai/claude-code@2.1.332",
             cpe: "cpe:2.3:a:anthropic:claude_code:2.1.332:*:*:*:*:*:*:*",
             producer: "Anthropic"
           } = HarnessIdentity.identify("claude_code", "2.1.332")

    # Codex's CLI numbering is npm's; its extension's is not, and is listed
    # unversioned beside it.
    codex = HarnessIdentity.identify("codex", "0.147.0")
    assert codex.purl == "pkg:npm/%40openai/codex@0.147.0"
    assert "pkg:vscode-extension/openai/chatgpt" in codex.purls
    refute Enum.any?(codex.purls, &String.contains?(&1, "@0.147.0"))
    assert codex.cpe == nil

    # Roo Code's user agent carries the extension's version.
    assert HarnessIdentity.identify("roo_code", "3.54.0").purl ==
             "pkg:vscode-extension/rooveterinaryinc/roo-cline@3.54.0"

    # Cline's two channels have separate version lines, so a version, if
    # one ever arrived, would name neither.
    cline = HarnessIdentity.identify("cline", "4.1.28")
    assert cline.purl == "pkg:vscode-extension/saoudrizwan/claude-dev"
    assert cline.cpe == "cpe:2.3:a:cline:cline:*:*:*:*:*:*:*:*"

    # OpenCode keeps the package advisories are filed under first.
    assert HarnessIdentity.identify("opencode", "1.19.6").purl == "pkg:npm/opencode-ai"
  end

  test "no version observed is an unversioned identifier" do
    assert HarnessIdentity.identify("claude_code", nil).purl ==
             "pkg:npm/%40anthropic-ai/claude-code"

    assert HarnessIdentity.identify("claude_code", nil).cpe ==
             "cpe:2.3:a:anthropic:claude_code:*:*:*:*:*:*:*:*"
  end

  test "a harness with no registry package is named by its CPE alone" do
    cursor = HarnessIdentity.identify("cursor", nil)
    assert cursor.purl == nil and cursor.purls == []
    assert cursor.cpe == "cpe:2.3:a:anysphere:cursor:*:*:*:*:*:*:*:*"

    assert HarnessIdentity.identify("zed", "1.30.2").cpe ==
             "cpe:2.3:a:zed:zed:1.30.2:*:*:*:*:*:*:*"
  end

  test "rows hold coordinates and producers only, never a person" do
    for name <- HarnessIdentity.names(), entry = HarnessIdentity.entry(name), is_map(entry) do
      assert Map.keys(entry) |> Enum.sort() == [:cpe, :cpe_versioned, :note, :packages, :producer]

      for package <- entry.packages do
        assert package.type in ~w(npm pypi hex brew vscode-extension), name
        refute package.name =~ "@"
      end

      refute inspect(entry) =~ ~r/[^\s@]+@[^\s@]+\.[a-z]{2,}/
    end
  end
end
