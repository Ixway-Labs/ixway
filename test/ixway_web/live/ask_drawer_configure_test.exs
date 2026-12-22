defmodule IxwayWeb.AskDrawerConfigureTest do
  @moduledoc """
  Ask for a reader whose dashboard is Configure alone: finance
  and a security administrator get the drawer on the Configure areas they
  may open and nowhere else, offered the guide and the settings tools and no
  data tool, and `get_settings` answers only for their own areas.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest
  import IxwayWeb.AskUI, only: [await_question: 1]

  alias Ixway.AskStubBackend
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Lemieux.Providers.Scripted

  @query %{"from" => "projects", "aggregate" => [%{"count" => true}]}

  setup do
    original_gateway = Application.get_env(:ixway, Ixway.Gateway)
    original_ask = Application.get_env(:ixway, Ixway.Ask)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original_gateway)
      Registry.reload()

      if original_ask,
        do: Application.put_env(:ixway, Ixway.Ask, original_ask),
        else: Application.delete_env(:ixway, Ixway.Ask)

      for key <- ~w(ask.enabled ask.model ask.mode), do: :ets.delete(SettingsCache.table(), key)
    end)

    :ok
  end

  defp signed_in(conn, role), do: log_in_user(conn, user_fixture(%{role: role}))

  defp drawer(conn, path) do
    {:ok, view, _html} = live(conn, path)
    {view, find_live_child(view, "ask-drawer-live")}
  end

  defp ask(drawer, location, question) do
    render_hook(drawer, "open", %{"location" => location})

    drawer
    |> form("#ask-drawer-form", %{"question" => question})
    |> render_submit()

    await_question(drawer)
  end

  defp tool_names(request), do: Enum.map(request.tools, &Lemieux.Tool.name/1)

  defp results(request, name) do
    for %{type: :tool_result, payload: %{"name" => ^name, "output" => output, "error" => false}} <-
          request.entries,
        do: Jason.decode!(output)
  end

  describe "finance" do
    setup %{conn: conn}, do: %{conn: signed_in(conn, "finance")}

    test "on Pricing asks with the guide and Pricing's settings, and gateway.* is not visible",
         %{conn: conn} do
      provider =
        enable!([
          {:tool_call, "get_settings", %{"keys" => ["pricing.tariffs", "gateway.topology"]}},
          {:tool_call, "get_settings", %{"area" => "providers"}},
          {:text, ["Tariffs are unset (setting:pricing.tariffs); the topology is not visible."]}
        ])

      {view, drawer} = drawer(conn, ~p"/configure/pricing")
      assert has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))
      refute has_element?(drawer, "#ask-drawer-full")

      ask(drawer, "/configure/pricing", "What are our tariffs, and which backends do we have?")

      [first | _] = requests = Scripted.requests(provider)
      assert tool_names(first) == ~w(read_docs get_settings page_context)
      refute first.system =~ "run_query"

      [keys, area] = results(List.last(requests), "get_settings")
      assert Enum.map(keys["settings"], & &1["key"]) == ["pricing.tariffs"]
      assert keys["not_visible"] == 1
      refute Jason.encode!(keys) =~ "backends"
      assert area["settings"] == []
      assert area["not_visible"] > 0

      assert has_element?(drawer, ~s|#ask-drawer-answer a[href^="/configure/pricing"]|)
    end

    test "cannot reach run_query, which is neither offered nor run", %{conn: conn} do
      provider =
        enable!([
          {:tool_call, "run_query", %{"query" => @query}},
          {:text, ["Some number."]}
        ])

      {_view, drawer} = drawer(conn, ~p"/configure/pricing")
      ask(drawer, "/configure/pricing", "How many projects are there?")

      [first | _] = requests = Scripted.requests(provider)
      refute "run_query" in tool_names(first)
      assert Enum.flat_map(requests, &results(&1, "run_query")) == []
      refute has_element?(drawer, "#ask-drawer-result-1")
      assert has_element?(drawer, "#ask-drawer-ungrounded")
    end

    test "has no Ask off Configure, and moving off Configure closes the panel", %{conn: conn} do
      enable!([])

      {view, drawer} = drawer(conn, ~p"/me")
      refute has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))
      render_hook(drawer, "open", %{"location" => "/me"})
      refute has_element?(drawer, "#ask-drawer[data-open]")

      render_hook(drawer, "open", %{"location" => "/configure/pricing"})
      assert has_element?(drawer, "#ask-drawer[data-open]")

      render_hook(drawer, "location", %{"location" => "/configure/providers"})
      refute has_element?(drawer, "#ask-drawer[data-open]")
    end
  end

  describe "a security administrator" do
    setup %{conn: conn}, do: %{conn: signed_in(conn, "security_admin")}

    test "is limited to their own areas", %{conn: conn} do
      provider =
        enable!([
          {:tool_call, "get_settings", %{"keys" => ["gateway.raw_capture", "pricing.tariffs"]}},
          {:text, ["Capture is off (setting:gateway.raw_capture)."]}
        ])

      {view, drawer} = drawer(conn, ~p"/configure/data")
      assert has_element?(view, ~s(#search-ask-open[aria-label="Search / Ask"]))

      # Pricing is not theirs: an open from there is refused.
      render_hook(drawer, "open", %{"location" => "/configure/pricing"})
      refute has_element?(drawer, "#ask-drawer[data-open]")

      ask(drawer, "/configure/data", "Is capture on, and what are the tariffs?")

      [first | _] = requests = Scripted.requests(provider)
      assert tool_names(first) == ~w(read_docs get_settings page_context)

      [read] = results(List.last(requests), "get_settings")
      assert Enum.map(read["settings"], & &1["key"]) == ["gateway.raw_capture"]
      assert read["not_visible"] == 1
    end
  end

  defp enable!(script) do
    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "ask-configure-backend",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["ask-stub-model"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    {:ok, _} = Settings.put("ask.enabled", true, nil, "test")
    {:ok, _} = Settings.put("ask.model", "ask-stub-model", nil, "test")
    {:ok, _} = Settings.put("ask.mode", "tools", nil, "test")

    {:ok, key, _token} =
      Keys.create_key(%{name: "ask-configure-#{System.unique_integer([:positive])}", role: "ask"})

    on_exit(fn -> Keys.revoke_key(key.name) end)

    provider = AskStubBackend.provider(script)
    Application.put_env(:ixway, Ixway.Ask, provider: provider)
    provider
  end
end
