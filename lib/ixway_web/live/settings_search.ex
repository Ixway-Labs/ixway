defmodule IxwayWeb.SettingsSearch do
  @moduledoc """
  The configured-object half of Settings search: keys, provider credentials,
  Codex accounts, people, org units, backends, routing profiles and price
  overrides, matched by name, and the tasks operators name in their own words
  ("budget", "rate limit", "api key", "price", "add backend").

  It reads only lists `IxwayWeb.SettingsLive` has already loaded, so a
  keystroke costs a walk over rows in memory and never a query. Each hit
  links to the anchor its row already renders under, in the section that
  renders it; the two paged tables (keys and price overrides) are reached
  with a `focus` parameter that turns to the page holding the row, because an
  anchor on page three is not on the page. Keys and the vault are on Access,
  another LiveView, so their hits navigate rather than patch.
  """

  use IxwayWeb, :verified_routes

  alias IxwayWeb.DashboardComponents

  # A task is found by the words people use for it, which are rarely the name
  # of the setting or object that does it: a budget is set by minting a key,
  # and prices arrive through an operation. `{id, name, words, area, tab,
  # params, anchor}`; the anchor is a `<details>` the page opens on arrival.
  @tasks [
    {"mint-key", "Mint a key",
     "mint create new key api key budget spend limit rate limits rpm tpm token limit", "access",
     "credentials", [], "mint-key"},
    {"keys", "Key budgets and rate limits",
     "keys api keys budget budgets spend limit rate limit rate limits rpm tpm", "access",
     "credentials", [], "settings-keys"},
    {"provider-credentials", "Provider credentials",
     "provider credential credentials api key secret secrets vault", "access", "secrets", [],
     "operator-secrets"},
    {"price-overrides", "Price overrides", "price prices pricing override overrides cost rate",
     "pricing", "prices", [], "pricing-overrides"},
    {"refresh-pricing", "Refresh provider pricing",
     "price prices pricing refresh load seed catalog catalogue provider", "pricing", "prices", [],
     "provider-catalogue"},
    {"add-backend", "Add a provider", "add new connect backend provider", "providers", "cloud",
     [new: "backend"], nil},
    {"compression", "Compression (request shaping)",
     "compression compress compressing request shaping shape prompt context tokens",
     "optimization", "shaping", [], "settings-shaping"}
  ]

  @typedoc "One configured object that matched, and where it lives."
  @type hit :: %{
          id: String.t(),
          name: String.t(),
          kind: String.t(),
          location: String.t(),
          href: String.t(),
          patch?: boolean()
        }

  @typedoc "The lists the page already holds, by the name it holds them under."
  @type sources :: %{
          optional(:keys) => [map()],
          optional(:secrets) => [map()],
          optional(:codex_accounts) => [map()],
          optional(:roster) => [map()],
          optional(:units) => [map()],
          optional(:backends) => [map()],
          optional(:routing_profiles) => [map()],
          optional(:overrides) => [map()]
        }

  @doc """
  Every task and configured object whose words contain each word of `query`,
  case-insensitively: tasks first, then objects in the order the page lists
  them, access first, then providers and routing.
  """
  @spec objects(sources :: sources(), query :: String.t()) :: [hit()]
  def objects(sources, query) when is_binary(query) do
    case query |> String.downcase() |> String.split() do
      [] ->
        []

      words ->
        sources
        |> candidates()
        |> Enum.filter(fn {haystack, _hit} ->
          Enum.all?(words, &String.contains?(haystack, &1))
        end)
        |> Enum.map(fn {_haystack, hit} -> hit end)
    end
  end

  defp candidates(sources) do
    objects =
      Enum.flat_map(
        [
          {:keys, &key/1},
          {:secrets, &secret/1},
          {:codex_accounts, &codex_account/1},
          {:roster, &person/1},
          {:units, &unit/1},
          {:backends, &backend/1},
          {:routing_profiles, &routing_profile/1},
          {:overrides, &override/1}
        ],
        fn {source, build} ->
          sources |> Map.get(source, []) |> Enum.map(build)
        end
      )

    Enum.map(@tasks, &task/1) ++ objects
  end

  defp task({id, name, words, area, tab, params, anchor}) do
    path = IxwayWeb.Configure.tab_path(area, tab, params)
    tab_label = Enum.find_value(IxwayWeb.Configure.pages(area), &(&1.id == tab && &1.label))
    area_label = IxwayWeb.Configure.area(area).label

    {String.downcase(name <> " " <> words),
     %{
       id: "search-hit-task-#{id}",
       name: name,
       kind: "Task",
       location: if(tab_label, do: area_label <> " › " <> tab_label, else: area_label),
       href: if(anchor, do: path <> "#" <> anchor, else: path),
       patch?: area != "access"
     }}
  end

  defp key(key) do
    {kind, path} =
      case key.status do
        "active" ->
          {"Key", IxwayWeb.Configure.tab_path("access", "credentials", focus: "key-#{key.id}")}

        status ->
          {"Revoked key",
           IxwayWeb.Configure.tab_path("access", "credentials",
             keys: status,
             focus: "key-#{key.id}"
           )}
      end

    candidate(key.name, %{
      id: "search-hit-key-#{key.id}",
      name: key.name,
      kind: kind,
      location: "Access › Credentials",
      href: path <> "#key-#{key.id}",
      patch?: false
    })
  end

  defp secret(secret) do
    candidate(secret.name, %{
      id: "search-hit-secret-#{secret.name}",
      name: secret.name,
      kind: "Provider credential",
      location: "Access › Secrets",
      href:
        IxwayWeb.Configure.tab_path("access", "secrets") <>
          "#" <> anchor("secret-#{secret.name}"),
      patch?: false
    })
  end

  defp codex_account(account) do
    candidate(account.label, %{
      id: "search-hit-codex-#{account.id}",
      name: account.label,
      kind: "ChatGPT connection",
      location: "Providers & Models",
      href: IxwayWeb.Configure.tab_path("providers", nil) <> "#codex-account-#{account.id}",
      patch?: true
    })
  end

  defp person(%{principal: principal}) do
    candidate(principal.display_name, %{
      id: "search-hit-principal-#{principal.id}",
      name: principal.display_name,
      kind: principal_kind(principal.kind),
      location: "Organization › People",
      href: IxwayWeb.Configure.tab_path("organization", "people") <> "#principal-#{principal.id}",
      patch?: true
    })
  end

  defp unit(unit) do
    candidate(unit.path || unit.name, %{
      id: "search-hit-unit-#{unit.id}",
      name: unit.path || unit.name,
      kind: unit_kind(unit.kind),
      location: "Organization › Units",
      href: IxwayWeb.Configure.tab_path("organization", "units") <> "#unit-#{unit.id}",
      patch?: true
    })
  end

  # The label is searched as well as the id (`IxwayWeb.ProviderName`).
  defp backend(backend) do
    name = IxwayWeb.ProviderName.text(backend.id)

    candidate(name, %{
      id: "search-hit-backend-#{backend.id}",
      name: name,
      kind: "Backend",
      location: "Providers & Models",
      href:
        IxwayWeb.Configure.tab_path("providers", IxwayWeb.Configure.provider_tab(backend)) <>
          "#" <> anchor("connection-#{backend.id}"),
      patch?: true
    })
  end

  defp routing_profile(profile) do
    candidate(profile.name, %{
      id: "search-hit-profile-#{DashboardComponents.dom_slug(profile.name)}",
      name: profile.name,
      kind: "Routing profile",
      location: "Routing › Profiles",
      href:
        IxwayWeb.Configure.tab_path("routing", "profiles") <>
          "#routing-profile-#{DashboardComponents.dom_slug(profile.name)}",
      patch?: true
    })
  end

  defp override(row) do
    candidate(row.pattern, %{
      id: "search-hit-override-#{row.id}",
      name: row.pattern,
      kind: "Price override",
      location: "Model Pricing › Prices",
      href:
        IxwayWeb.Configure.tab_path("pricing", "prices") <>
          "#override-#{row.id}",
      patch?: true
    })
  end

  defp candidate(name, hit), do: {String.downcase(name || ""), hit}

  # Row ids carry names verbatim; the hash is percent-encoded so a name with
  # a space or a `#` still round-trips through the navigation hook's decode.
  defp anchor(id), do: URI.encode(id, &URI.char_unreserved?/1)

  defp principal_kind("human"), do: "Person"
  defp principal_kind("agent"), do: "Agent"
  defp principal_kind("service"), do: "Service"
  defp principal_kind(_other), do: "Person or agent"

  defp unit_kind("org"), do: "Organization"
  defp unit_kind("department"), do: "Department"
  defp unit_kind("team"), do: "Team"
  defp unit_kind(_other), do: "Org unit"
end
