defmodule IxwayWeb.SettingsObjectSearchTest do
  @moduledoc """
  Search on Settings finds the things an operator configures, not only the
  settings: a key by name lands on its row under Settings › Access › Credentials, even when the
  row is on a later page, and a backend by name lands on its row under Providers & Models.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Operator.SettingsCache
  alias Ixway.Repo

  setup :register_and_log_in_owner

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    :ets.delete(SettingsCache.table(), "gateway.topology")

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "search-fleet-box",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          models: ["search-model"],
          priority: 10
        }
      ],
      aliases: [],
      intents: [],
      baseline: nil
    )

    :ok = Registry.reload()

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), "gateway.topology")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  test "a key's name finds the key and opens its credentials at the page holding its row", %{
    conn: conn
  } do
    # Twenty-six keys ahead of it push the target onto the key table's second
    # page, where an anchor alone would land on nothing.
    ids =
      for n <- 1..26 do
        {:ok, key, _token} = Keys.create_key(%{name: "filler-#{n}"})
        key.id
      end

    # Mint times have second precision and UUIDs break ties. Make the target
    # land on page two regardless of how quickly the fixtures were inserted.
    earlier = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second)

    assert {26, nil} =
             Repo.update_all(from(key in Key, where: key.id in ^ids), set: [inserted_at: earlier])

    {:ok, target, _token} = Keys.create_key(%{name: "Nightly Evals"})

    {:ok, view, _html} = live(conn, ~p"/configure/providers")
    href = "/configure/access?focus=key-#{target.id}&tab=credentials#key-#{target.id}"

    assert [
             %{
               "name" => "Nightly Evals",
               "subtitle" => "Key · Access › Credentials",
               "perform" => %{"to" => ^href}
             }
           ] =
             Enum.filter(palette_search(view, "nightly evals"), &(&1["source"] == "objects"))

    refute has_element?(view, "#key-#{target.id}")
    {:ok, access, _html} = live(conn, href)

    assert has_element?(access, "#settings-keys #key-#{target.id}", "Nightly Evals")
  end

  test "a backend's name finds its row where it is edited", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/configure/routing")
    href = "/configure/providers?tab=local#connection-search-fleet-box"
    assert href in palette_paths(view, "fleet-box")
    {:ok, view, _html} = live(conn, href)
    assert has_element?(view, "#connection-search-fleet-box")
  end

  test "settings and configured items are listed together in the palette", %{conn: conn} do
    {:ok, _key, _token} = Keys.create_key(%{name: "retention probe"})

    {:ok, view, _html} = live(conn, ~p"/configure/providers")
    results = palette_search(view, "retention")
    assert Enum.any?(results, &(&1["name"] == "retention probe" and &1["source"] == "objects"))
    assert Enum.any?(results, &(&1["source"] == "settings"))
    refute has_element?(view, "#settings-search")
  end
end
