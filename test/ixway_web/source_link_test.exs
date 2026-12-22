defmodule IxwayWeb.SourceLinkTest do
  @moduledoc """
  The AGPL-3.0 §13 Source link: present on every kind of browser page
  (sign-in, the signed-in shell, standalone controller pages, error pages),
  resolving to the running commit, and overridable by a fork.

  Not async: it sets `IXWAY_SOURCE_REVISION` and the application environment.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  alias Ixway.SourceCode
  alias IxwayWeb.MCP.OAuthConsentHTML

  @revision "0123456789abcdef0123456789abcdef01234567"
  @commit_url "https://github.com/Ixway-Labs/ixway/tree/#{@revision}"
  @fork "https://git.example.test/acme/ixway-fork/src/commit/abc123"

  setup do
    previous_revision = System.get_env("IXWAY_SOURCE_REVISION")
    previous_config = Application.get_env(:ixway, SourceCode)
    System.put_env("IXWAY_SOURCE_REVISION", @revision)
    Application.delete_env(:ixway, SourceCode)

    on_exit(fn ->
      restore_env("IXWAY_SOURCE_REVISION", previous_revision)

      if previous_config,
        do: Application.put_env(:ixway, SourceCode, previous_config),
        else: Application.delete_env(:ixway, SourceCode)
    end)
  end

  describe "Ixway.SourceCode.url/0" do
    test "names the running commit in the upstream repository" do
      assert SourceCode.url() == @commit_url
    end

    test "falls back to the repository when the build recorded no commit" do
      for value <- [nil, "unknown", "ABCDEF", String.duplicate("a", 39)] do
        restore_env("IXWAY_SOURCE_REVISION", value)
        assert SourceCode.url() == "https://github.com/Ixway-Labs/ixway"
      end
    end

    test "a fork's IXWAY_SOURCE_URL wins over the upstream commit" do
      Application.put_env(:ixway, SourceCode, url: @fork)
      assert SourceCode.url() == @fork
    end
  end

  describe "rendered pages" do
    test "the sign-in page links the running commit", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/users/log-in")
      assert has_element?(view, ~s(a#source-link[href="#{@commit_url}"]), "Source")
    end

    test "the signed-in shell links the running commit on every space", %{conn: conn} do
      conn = log_in_user(conn, user_fixture(%{role: "owner"}))

      for path <- [~p"/me", ~p"/configure/instance"] do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, ~s(#dashboard-navigation a#source-link[href="#{@commit_url}"]))
      end
    end

    test "a fork's override reaches the page", %{conn: conn} do
      Application.put_env(:ixway, SourceCode, url: @fork)
      {:ok, view, _html} = live(conn, ~p"/users/log-in")
      assert has_element?(view, ~s(a#source-link[href="#{@fork}"]))
    end

    test "error pages and standalone sign-in pages carry it" do
      pages = [
        Phoenix.Template.render_to_string(IxwayWeb.ErrorHTML, "404", "html", []),
        Phoenix.Template.render_to_string(IxwayWeb.ErrorHTML, "500", "html", []),
        rendered_to_string(IxwayWeb.OIDCHTML.continue_signin(%{path: "/auth/x"})),
        rendered_to_string(OAuthConsentHTML.continue(%{path: "/x"})),
        rendered_to_string(OAuthConsentHTML.failure(%{message: "no"}))
      ]

      for page <- pages do
        assert page =~ ~s(id="source-link" href="#{@commit_url}")
      end
    end
  end

  test "every page that draws its own <main> outside the shared layout renders the link" do
    missing =
      for file <- Path.wildcard("lib/ixway_web/**/*.{ex,heex}"),
          file != "lib/ixway_web/components/layouts.ex",
          source = File.read!(file),
          source =~ "<main",
          not (source =~ "<Layouts.app"),
          not (source =~ "<.source_link"),
          do: file

    assert missing == [], "Add <.source_link /> to: " <> Enum.join(missing, ", ")
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
