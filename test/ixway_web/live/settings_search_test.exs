defmodule IxwayWeb.SettingsSearchTest do
  @moduledoc """
  Settings search over configured objects: every kind the page configures
  is found by name, and each hit names the anchor its row renders under.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Configure.Search
  alias IxwayWeb.SettingsSearch

  @sources %{
    keys: [
      %{id: "k-1", name: "Team Platform", status: "active"},
      %{id: "k-2", name: "old platform key", status: "revoked"}
    ],
    secrets: [%{name: "anthropic_prod"}],
    codex_accounts: [%{id: "c-1", label: "Research Codex"}],
    roster: [%{principal: %{id: "p-1", display_name: "Ada Lovelace", kind: "human"}}],
    units: [%{id: "u-1", name: "platform", path: "acme/platform", kind: "team"}],
    backends: [%{id: "ollama-box"}],
    routing_profiles: [%{name: "ixway/auto"}],
    overrides: [%{id: "o-1", pattern: "claude-sonnet-*"}]
  }

  defp hrefs(query), do: @sources |> SettingsSearch.objects(query) |> Enum.map(& &1.href)

  test "a blank query finds nothing" do
    assert SettingsSearch.objects(@sources, "   ") == []
  end

  test "every word must appear in the name, case-insensitively" do
    assert [%{name: "Team Platform", kind: "Key"}] =
             SettingsSearch.objects(@sources, "PLATFORM team")
  end

  test "a key opens Access › Credentials at the page holding its row; a revoked one under Archived" do
    assert hrefs("team platform") == [
             "/configure/access?focus=key-k-1&tab=credentials#key-k-1"
           ]

    assert [%{kind: "Revoked key", href: href, patch?: false}] =
             SettingsSearch.objects(@sources, "old")

    assert href == "/configure/access?focus=key-k-2&keys=revoked&tab=credentials#key-k-2"
  end

  test "each other kind lands on the anchor its row renders under" do
    assert hrefs("anthropic_prod") == ["/configure/access?tab=secrets#secret-anthropic_prod"]
    assert hrefs("research") == ["/configure/providers#codex-account-c-1"]
    assert hrefs("lovelace") == ["/configure/organization?tab=people#principal-p-1"]
    assert hrefs("acme") == ["/configure/organization#unit-u-1"]
    assert hrefs("ollama") == ["/configure/providers?tab=cloud#connection-ollama-box"]
    assert hrefs("auto") == ["/configure/routing#routing-profile-ixway-auto"]

    assert hrefs("sonnet") == [
             "/configure/pricing#override-o-1"
           ]
  end

  test "hits across kinds keep the page's order, and only Settings targets patch" do
    hits = SettingsSearch.objects(@sources, "platform")

    assert Enum.map(hits, & &1.kind) == ["Key", "Revoked key", "Team"]
    # Keys live on Access, another LiveView, so their hits navigate.
    assert Enum.map(hits, & &1.patch?) == [false, false, true]

    # A backend opens where it is edited, never the read-only Fleet page.
    assert [%{patch?: true, location: "Providers & Models"}] =
             SettingsSearch.objects(@sources, "box")
  end

  test "a name that needs encoding still reaches its anchor" do
    sources = %{backends: [%{id: "gpu box#2"}]}

    assert [%{href: "/configure/providers?tab=cloud#connection-gpu%20box%232"}] =
             SettingsSearch.objects(sources, "gpu")
  end

  describe "the words operators use for a task" do
    defp task_hrefs(query),
      do: for(%{kind: "Task", href: href} <- SettingsSearch.objects(%{}, query), do: href)

    test "budget and rate limit find minting a key and the keys that carry them" do
      for query <- ["budget", "rate limit", "Rate limits", "spend limit"] do
        assert "/configure/access?tab=credentials#mint-key" in task_hrefs(query), query
        assert "/configure/access?tab=credentials#settings-keys" in task_hrefs(query), query
      end
    end

    test "api key finds minting a key and the provider credential vault" do
      assert "/configure/access?tab=credentials#mint-key" in task_hrefs("api key")
      assert "/configure/access?tab=secrets#operator-secrets" in task_hrefs("api key")
    end

    test "price finds the overrides and the operation that loads provider prices" do
      for query <- ["price", "prices", "pricing"] do
        assert "/configure/pricing#pricing-overrides" in task_hrefs(query), query
        # Finance runs Refresh provider pricing from Prices.
        assert "/configure/pricing#provider-catalogue" in task_hrefs(query), query
      end
    end

    test "add backend opens the backend editor" do
      assert task_hrefs("add backend") == ["/configure/providers?new=backend&tab=cloud"]
    end

    test "a task hit names where it lands, and patches only within Settings" do
      assert [%{id: "search-hit-task-mint-key", patch?: false, location: location} | _] =
               SettingsSearch.objects(%{}, "budget")

      assert location == "Access › Credentials"

      assert [%{patch?: true}] =
               for(
                 %{id: "search-hit-task-add-backend"} = hit <-
                   SettingsSearch.objects(%{}, "add backend"),
                 do: hit
               )
    end

    test "an unrelated word finds no task" do
      assert task_hrefs("latency") == []
    end
  end

  # ADR-0254: the interface calls request shaping compression, and either
  # name finds it.
  test "compression, compress and shaping all find the compression area and its settings" do
    for query <- ["compression", "compress", "shaping"] do
      assert "/configure/optimization#settings-shaping" in hrefs(query), query

      keys = query |> Search.settings() |> Enum.map(& &1.key)
      assert "shaping.enabled" in keys, query
      assert "shaping.families" in keys, query
    end
  end
end
