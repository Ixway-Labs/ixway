defmodule IxwayWeb.OnboardingComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias IxwayWeb.{ClipboardComponents, OnboardingComponents}

  describe "copy_block/1" do
    test "renders the value with a copy button pointed at it" do
      html =
        render_component(&ClipboardComponents.copy_block/1,
          id: "secret",
          value: "ixk_abc{not-interpolated}",
          label: "model key"
        )

      document = LazyHTML.from_fragment(html)

      assert document |> LazyHTML.query("#secret-value") |> LazyHTML.text() ==
               "ixk_abc{not-interpolated}"

      button = LazyHTML.query(document, "button#secret-copy")
      assert LazyHTML.attribute(button, "data-copy-target") == ["secret-value"]
      assert LazyHTML.attribute(button, "aria-label") == ["Copy model key"]
      assert [hook] = LazyHTML.attribute(button, "phx-hook")
      assert hook =~ "CopyToClipboard"
    end
  end

  describe "get_started/1" do
    test "says the steps can be done from a coding harness through the MCP" do
      html =
        render_component(&OnboardingComponents.get_started/1, id: "start", connect_open?: true)

      document = LazyHTML.from_fragment(html)

      assert LazyHTML.text(LazyHTML.query(document, "#start-mcp")) =~ "Claude Code"

      assert LazyHTML.attribute(LazyHTML.query(document, "#start-mcp-link"), "href") == [
               "/me/keys?type=mcp&preset=setup"
             ]
    end

    test "compact setup help keeps provider authentication and client configuration reachable" do
      html =
        render_component(&OnboardingComponents.get_started/1,
          id: "help",
          compact: true,
          connect_open?: true
        )

      document = LazyHTML.from_fragment(html)

      refute html =~ "md:grid-cols-3"
      assert LazyHTML.text(document) =~ "authentication"
      assert LazyHTML.text(document) =~ "then choose a model"

      assert LazyHTML.attribute(LazyHTML.query(document, "#help-backend"), "href") == [
               "/configure/providers?new=provider&tab=cloud"
             ]

      assert LazyHTML.attribute(LazyHTML.query(document, "#help-key"), "href") == [
               "/me/keys/connect"
             ]

      assert LazyHTML.attribute(LazyHTML.query(document, "#help-harness"), "href") == [
               "/me/keys/connect"
             ]
    end

    test "links the three steps in order and shows the gateway URL to copy" do
      html =
        render_component(&OnboardingComponents.get_started/1, id: "start", connect_open?: true)

      document = LazyHTML.from_fragment(html)

      hrefs =
        for id <- ~w(start-backend start-key start-harness) do
          document |> LazyHTML.query("##{id}") |> LazyHTML.attribute("href")
        end

      # The backend step opens the Add backend editor, not the read-only Fleet page.
      assert hrefs == [
               ["/configure/providers?new=provider&tab=cloud"],
               ["/me/keys/connect"],
               ["/me/keys/connect"]
             ]

      key_settings = LazyHTML.query(document, "#start-key-settings")
      assert LazyHTML.attribute(key_settings, "href") == ["/configure/access?tab=credentials"]
      assert LazyHTML.text(key_settings) =~ "Settings › Access › Credentials"
      refute LazyHTML.text(key_settings) =~ "Access & people"

      assert document |> LazyHTML.query("#start-base-url-value") |> LazyHTML.text() ==
               IxwayWeb.Endpoint.url()
    end
  end
end
