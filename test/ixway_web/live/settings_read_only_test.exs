defmodule IxwayWeb.SettingsReadOnlyTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Ixway.Commands
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Repo
  alias IxwayWeb.GridHelpers

  setup :register_and_log_in_owner

  setup do
    original = Application.fetch_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:ixway, :demo_runtime, value)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    :ok
  end

  test "read-only settings retain filters and paging while refusing writes", %{conn: conn} do
    {:ok, key, _discarded} =
      Keys.create_key(%{name: "readonly-filter-fixture", status: "revoked"})

    # This row must be on the first page; second-resolution mint times tie.
    Repo.update!(Ecto.Changeset.change(key, inserted_at: DateTime.add(key.inserted_at, -60)))

    for index <- 1..26 do
      {:ok, _key, _discarded} =
        Keys.create_key(%{name: "readonly-pager-#{index}", status: "revoked"})
    end

    # The key list lives on Access › Credentials.
    {:ok, view, _html} = live(conn, ~p"/configure/access?tab=credentials")
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    refute Commands.writable?()
    refute has_element?(view, "#key-#{key.id}")
    view |> form("#key-status-filter", key_filter: %{status: ["revoked"]}) |> render_change()
    assert_patch(view, "/configure/access?keys=revoked&tab=credentials")
    assert has_element?(view, "#key-#{key.id}")
    assert Masu.Test.total(view, GridHelpers.grid_id(view, "settings-keys")) == 27
    view |> form("#settings-keys-table-pager-size-form", per_page: "50") |> render_change()
    assert has_element?(view, ~s(#settings-keys-table-pager-size option[value="50"][selected]))
    assert length(GridHelpers.page_rows(view, "settings-keys")) == 27
    view |> form("#settings-keys-table-pager-size-form", per_page: "25") |> render_change()
    Masu.Test.page(view, GridHelpers.grid_id(view, "settings-keys"), 2)
    assert length(GridHelpers.page_rows(view, "settings-keys")) == 2

    render_click(view, "mint", %{
      "key" => %{"name" => "must-not-exist", "scope" => "unrestricted"}
    })

    {:ok, settings, _html} = live(conn, ~p"/configure/instance")
    assert Enum.any?(palette_paths(settings, "retention"), &String.contains?(&1, "#setting-"))

    refute Repo.get_by(Key, name: "must-not-exist")
    assert Repo.aggregate(Key, :count) == 27
  end

  test "read interactions refresh the current authority before dispatch", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/configure/instance")
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})

    Repo.update!(
      Ecto.Changeset.change(user, role: "member", access_version: user.access_version + 1)
    )

    view
    |> element("#platform-commands")
    |> render_hook("jumon:search", %{"v" => 1, "ref" => 1, "query" => "retention"})

    assert_redirect(view, ~p"/me")
  end
end
