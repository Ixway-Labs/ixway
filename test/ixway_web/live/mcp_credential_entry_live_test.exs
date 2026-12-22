defmodule IxwayWeb.MCPCredentialEntryLiveTest do
  @moduledoc """
  The credential-entry page (ADR-0281 decision 6): only the holder, signed in
  and freshly assured, stores a new secret; the value never comes back.
  """
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.MCP.{Context, CredentialEntries, CredentialEntry, Grant, Tokens}
  alias Ixway.Operator.{Secret, SecretChange, Secrets}

  @value "sk-live-do-not-show-0123456789"

  setup %{conn: conn} = context do
    user = user_fixture(%{role: "owner"})
    opts = context |> Map.take([:token_method]) |> Enum.into([])
    %{conn: log_in_user(conn, user, opts), user: user, mcp: mcp(user)}
  end

  defp mcp(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "Laptop harness",
        scopes: ["self:read"],
        all_projects: true
      })

    %Context{
      scope: Access.scope(%{id: user.id}),
      grant: %Grant{
        token_id: token.id,
        user_id: user.id,
        name: token.name,
        scopes: MapSet.new([:admin_read]),
        project_ids: :all,
        revision: token.revision,
        expires_at: token.expires_at
      },
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate()
    }
  end

  defp entry!(mcp) do
    {:ok, entry, path} =
      CredentialEntries.create(mcp, %{"label" => "OpenAI API key", "purpose" => "provider"})

    {entry, path}
  end

  defp save(view, value),
    do: view |> form("#mcp-credential-form", credential: %{value: value}) |> render_submit()

  test "the holder stores a new secret once, and the value never comes back", %{
    conn: conn,
    mcp: mcp
  } do
    {entry, path} = entry!(mcp)
    {:ok, view, html} = live(conn, path)

    assert html =~ "OpenAI API key"
    assert has_element?(view, "#mcp-credential-purpose", "Provider key")
    assert_no_page_diff(view)
    assert has_element?(view, "#mcp-credential-warning", "written by your coding harness")
    assert has_element?(view, "#mcp-credential-name", entry.secret_name)
    assert has_element?(view, "#mcp-credential-token", "Laptop harness")
    assert has_element?(view, "#mcp-credential-value[type=password]")
    refute has_element?(view, "#mcp-credential-reauthenticate")

    html = save(view, @value)

    refute html =~ @value
    refute render(view) =~ @value
    assert has_element?(view, "#mcp-credential-stored", "Your harness can continue.")
    refute has_element?(view, "#mcp-credential-form")
    refute inspect(:sys.get_state(view.pid)) =~ @value

    assert {:ok, @value} = Secrets.fetch(entry.secret_name)

    assert [%SecretChange{source: "mcp", action: "created"}] =
             Repo.all(from c in SecretChange, where: c.secret_name == ^entry.secret_name)

    assert CredentialEntries.status(mcp, entry.id) == {:ok, :stored}

    # The page is single-use.
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#mcp-credential-refused", "already used")
    refute has_element?(view, "#mcp-credential-form")
  end

  test "another person sees a refusal and no form", %{mcp: mcp} do
    {entry, path} = entry!(mcp)
    other = log_in_user(build_conn(), user_fixture(%{role: "owner"}))

    {:ok, view, _html} = live(other, path)
    assert has_element?(view, "#mcp-credential-refused", "opened for someone else")
    refute has_element?(view, "#mcp-credential-form")
    refute render(view) =~ entry.secret_name
  end

  test "an expired page says so", %{conn: conn, mcp: mcp} do
    {entry, path} = entry!(mcp)

    Repo.update_all(from(e in CredentialEntry, where: e.id == ^entry.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -60)]
    )

    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#mcp-credential-refused", "expired")
    refute has_element?(view, "#mcp-credential-form")
  end

  test "an existing secret is never overwritten", %{conn: conn, mcp: mcp} do
    {entry, path} = entry!(mcp)
    {:ok, view, _html} = live(conn, path)

    {:ok, _} = Secrets.put(%{name: entry.secret_name, purpose: "provider", value: "kept"})

    html = save(view, @value)
    refute html =~ @value
    assert has_element?(view, "#mcp-credential-error", "already exists")
    assert {:ok, "kept"} = Secrets.fetch(entry.secret_name)
  end

  @tag token_method: "magic_link"
  test "a lapsed sign-in shows the way back to this page", %{conn: conn, mcp: mcp} do
    {entry, path} = entry!(mcp)
    {:ok, view, _html} = live(conn, path)

    assert has_element?(view, "#mcp-credential-reauthenticate")
    assert has_element?(view, "#mcp-credential-save[disabled]")

    href =
      view
      |> element("#mcp-credential-sign-in")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> List.first()

    assert URI.decode_query(URI.parse(href).query)["return_to"] == path

    # Forcing the event stores nothing.
    render_submit(view, "save", %{"credential" => %{"value" => @value}})
    assert has_element?(view, "#mcp-credential-error", "recent sign-in")
    refute render(view) =~ @value
    refute Repo.get(Secret, entry.secret_name)
  end

  test "signing in first comes back to the page", %{mcp: mcp} do
    {_entry, path} = entry!(mcp)

    conn = build_conn() |> init_test_session(%{}) |> get(path)
    assert redirected_to(conn) == "/users/log-in"
    assert get_session(conn, :user_return_to) == path
  end

  test "the page address is an accepted sign-in destination" do
    path = "/configure/mcp-changes/credential/" <> String.duplicate("a", 43)
    assert IxwayWeb.UserAuth.safe_return_to(path) == path
    assert IxwayWeb.UserAuth.privileged_return_to?(path)
    refute IxwayWeb.UserAuth.safe_return_to("/configure/mcp-changes/credential/x")

    plan = "/configure/mcp-changes/" <> Ecto.UUID.generate()
    assert IxwayWeb.UserAuth.safe_return_to(plan) == plan
    assert IxwayWeb.UserAuth.privileged_return_to?(plan)
    refute IxwayWeb.UserAuth.safe_return_to("/configure/mcp-changes/not-an-id")
  end
end
