defmodule Ixway.MCP.Toolsets.AdminSetup.ConfigReaders do
  @moduledoc """
  Reads of Configure's structured objects for `Ixway.MCP.Toolsets.AdminSetup`:
  judges, routing profiles in full, the price each route is charged at and
  System One experiments. Each is what the matching Configure tab shows, so
  a harness can plan `judge.put`, `routing.profile.put` or `prices.override`
  against the state a person would see.

  Who reads what follows Configure: judges, profiles and experiments need
  the Routing area and prices the Model Pricing area
  (`Ixway.MCP.Toolsets.AdminSetup.Reach.settings_areas/1`). A setting the
  host hides on a managed install is not read.

  As in `Ixway.MCP.Toolsets.AdminSetup.Readers`, nothing here writes, and no
  result carries a secret value, a credential name or a full endpoint URL:
  a judge's credential is its source and whether it resolves now, and an
  endpoint is its host.
  """

  alias Ixway.Gateway.Routing.{Catalog, SystemOne}
  alias Ixway.ManagedPolicy
  alias Ixway.MCP.Context
  alias Ixway.MCP.Toolsets.AdminSetup.Reach
  alias Ixway.MCP.Toolsets.Support
  alias Ixway.Operator.{Connections, RoutingChanges, Secrets}
  alias Ixway.Pricing.RouteInspector
  alias Ixway.Routing.Intelligence.{Campaigns, Cards, Config}
  alias Ixway.Routing.Readiness
  alias Ixway.Security.CredentialEnv

  @routing "routing"
  @pricing "pricing"

  ## list_judges

  @doc "The judges of Gateway › Routing › Judges, with the profiles that use each."
  @spec list_judges(args :: map(), context :: Context.t()) :: {:ok, map()} | {:error, String.t()}
  def list_judges(args, %Context{scope: scope}) do
    with :ok <- area(scope, @routing, "Judges are in Gateway › Routing"),
         :ok <- host_visible(Config.setting(), "Judges") do
      document = Connections.stored_document()
      judges = Config.profiles() |> Enum.sort_by(&elem(&1, 0))

      judges(args["name"], judges, document, args)
    end
  end

  defp judges(nil, judges, document, args) do
    {page, next} = slice(judges, args)

    {:ok,
     %{
       source: "judges",
       judges: Enum.map(page, &judge(&1, document, false)),
       total: length(judges),
       next_offset: next,
       note: judges_note()
     }}
  end

  defp judges(name, judges, document, _args) do
    case List.keyfind(judges, name, 0) do
      nil ->
        names =
          if judges == [],
            do: "none yet",
            else: Enum.map_join(judges, ", ", &elem(&1, 0))

        {:error, "No judge is named #{inspect(name)}. Judges: #{names}."}

      judge ->
        {:ok, %{source: "judges", judges: [judge(judge, document, true)], note: judges_note()}}
    end
  end

  defp judges_note,
    do:
      "The judges as Routing › Judges shows them. credential is the source and whether it " <>
        "resolves now, never its name or value. Pass name for one judge's full capability " <>
        "cards. A routing profile uses a judge through strategy system_one with option " <>
        "profile set to the judge's name; plan judge.put to create or change one."

  defp judge({name, profile}, document, full?) do
    users = users(name, document)
    cards = profile["cards"] || []

    %{
      name: name,
      enabled: profile["enabled"],
      provider: profile["provider"],
      model: profile["model"],
      endpoint_host: host(profile),
      residency: profile["residency"],
      credential: credential(profile),
      api_enabled: profile["api_enabled"],
      allowed_api_keys: length(profile["api_key_ids"] || []),
      thresholds: Map.take(profile, ~w(threshold answer_threshold)),
      limits:
        Map.take(profile, ~w(timeout_ms max_request_bytes max_age_ms sample_rate max_queue_age_ms
                             max_concurrent calls_per_minute failure_limit)),
      budget: Map.take(profile, ~w(reservation_usd daily_budget_usd)),
      rates: if(profile["rates"] == %{}, do: nil, else: profile["rates"]),
      epoch: profile["epoch"],
      card_count: length(cards),
      cards:
        if(full?,
          do: Enum.map(cards, &card/1),
          else: Enum.map(cards, &Map.take(&1, ~w(backend model)))
        ),
      used_by:
        Enum.map(users, fn intent ->
          targets = for %{"backend" => _, "model" => _} = t <- intent["targets"] || [], do: t
          resolved = Cards.resolve(profile, targets)

          sourced = fn wanted ->
            for %{"backend" => backend, "model" => model} = target <- targets,
                Map.get(resolved, Config.target_id(target), %{source: nil}).source in wanted,
                do: "#{backend}/#{model}"
          end

          %{
            profile: intent["name"],
            mode: intent["mode"],
            models_without_card: sourced.([nil]),
            models_with_generated_card: sourced.([:model_card, :catalogue])
          }
        end)
    }
  end

  # A card's description is written by whoever authored the judge.
  defp card(card) do
    card
    |> Map.take(~w(backend model description))
    |> then(fn
      %{"description" => text} = taken ->
        %{taken | "description" => Support.untrusted(text, "judge_card_description")}

      taken ->
        taken
    end)
  end

  defp users(name, document) do
    for intent <- document["intents"] || [],
        RoutingChanges.strategy_module(intent) == SystemOne,
        get_in(intent, ["strategy", "opts", "profile"]) == name,
        do: intent
  end

  defp credential(%{"credential" => %{"secret" => name}}),
    do: %{source: "secret", resolves: secret?(name)}

  defp credential(%{"credential" => %{"env" => name}}),
    do: %{
      source: "env",
      resolves:
        not ManagedPolicy.managed?() and
          match?({:ok, _}, CredentialEnv.fetch(name))
    }

  defp credential(_none), do: %{source: "none", resolves: nil}

  # Whether the vault holds it, as the judge client would read it.
  defp secret?(name) do
    fetch = if ManagedPolicy.managed?(), do: &Secrets.fetch_provider/1, else: &Secrets.fetch/1
    match?({:ok, _}, fetch.(name))
  end

  defp host(%{"provider" => "typesafe"}), do: "api.typesafe.ai"

  defp host(%{"base_url" => url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _no_host -> nil
    end
  end

  defp host(_profile), do: nil

  ## list_routing_profiles

  @doc "Gateway › Routing › Profiles, each profile in full with its strategy's readiness."
  @spec list_routing_profiles(args :: map(), context :: Context.t()) ::
          {:ok, map()} | {:error, String.t()}
  def list_routing_profiles(args, %Context{scope: scope}) do
    with :ok <- area(scope, @routing, "Routing profiles are in Gateway › Routing"),
         :ok <- host_visible("gateway.topology", "Routing profiles") do
      intents = Connections.stored_document()["intents"] || []

      intents =
        case args["name"] do
          nil -> intents
          name -> Enum.filter(intents, &(&1["name"] == name))
        end

      if intents == [] and args["name"] do
        {:error, "No organization routing profile is named #{inspect(args["name"])}."}
      else
        {page, next} = slice(intents, args)

        {:ok,
         %{
           source: "routing_profiles",
           profiles: Enum.map(page, &profile/1),
           total: length(intents),
           next_offset: next,
           note:
             "The organization's routing profiles as Routing › Profiles edits them, in the " <>
               "fields routing.profile.put takes. readiness is the strategy's own check: " <>
               "cannot_decide means it always falls back to declared order. Profiles a " <>
               "project built are listed by list_projects."
         }}
      end
    end
  end

  defp profile(intent) do
    module = RoutingChanges.strategy_module(intent)
    opts = get_in(intent, ["strategy", "opts"]) || %{}

    %{
      name: intent["name"],
      display_name: Support.untrusted(intent["display_name"], "profile_display_name"),
      subscription_pool: intent["subscription_pool"],
      targets: Enum.map(intent["targets"] || [], &target/1),
      strategy: strategy(module, intent),
      strategy_options: options(module, opts),
      mode: intent["mode"],
      minimum_quality: intent["capability"],
      pin: intent["pin"],
      requested_tier: intent["requested_tier"],
      location: location(intent),
      latency: intent["latency"],
      max_cost_per_mtok: intent["max_cost_per_mtok"],
      fallbacks:
        Map.new(intent["fallbacks"] || %{}, fn {trigger, target} -> {trigger, target(target)} end),
      readiness: readiness(module, opts, intent)
    }
  end

  defp strategy(nil, intent) do
    if ManagedPolicy.managed?(),
      do: "managed by your host",
      else: get_in(intent, ["strategy", "module"])
  end

  defp strategy(module, _intent), do: RoutingChanges.strategy_name(module)

  # Only the options the strategy's form draws, as a plan may set them.
  defp options(nil, _opts), do: %{}

  defp options(module, opts) do
    drawn = module |> Catalog.options() |> Enum.map(&Atom.to_string(&1.key))
    Map.take(opts, drawn)
  end

  defp location(%{"residency" => "local_only"}), do: "local_only"
  defp location(%{"local_first" => true}), do: "prefer_local"
  defp location(_intent), do: "any"

  defp readiness(nil, _opts, _intent), do: nil

  defp readiness(module, opts, intent) do
    %{status: status, reasons: reasons} = Readiness.check(module, opts, intent)
    %{status: status, reasons: Enum.map(reasons, &Map.take(&1, [:code, :text, :fix]))}
  end

  defp target(%{"backend" => backend, "model" => model}), do: "#{backend}/#{model}"
  defp target(other), do: other

  ## list_prices

  @doc "The rate each route a client can call is priced at, per meter, as Model Pricing › Prices shows."
  @spec list_prices(args :: map(), context :: Context.t()) :: {:ok, map()} | {:error, String.t()}
  def list_prices(args, %Context{scope: scope}) do
    with :ok <- area(scope, @pricing, "Prices are in Settings › Model Pricing") do
      query = args["query"] && String.downcase(args["query"])

      routes =
        for route <- RouteInspector.routes(),
            is_nil(args["backend"]) or route.backend == args["backend"],
            is_nil(query) or String.contains?(String.downcase(route.model), query),
            priced = price(route),
            not (args["unpriced_only"] == true and not priced.unpriced),
            do: priced

      {page, next} = slice(routes, args)

      {:ok,
       %{
         source: "prices",
         routes: page,
         total: length(routes),
         next_offset: next,
         note:
           "USD per million tokens, the row in force now for each meter, with its provenance " <>
             "(negotiated, override, amortized, catalog) and scope (provider or any). " <>
             "unpriced means input or output has no rate, so requests to it stay UNPRICED, " <>
             "never zero. Plan prices.seed or prices.override to fill one."
       }}
    end
  end

  defp price(route) do
    rates = RouteInspector.rates(route)

    %{
      backend: route.backend,
      model: route.model,
      unpriced: Enum.any?(rates, &(&1.meter in ~w(input output) and is_nil(&1.rate))),
      rates:
        Enum.map(rates, fn rate ->
          Map.take(rate, [:meter, :rate, :provenance, :scope, :pattern, :since])
        end)
    }
  end

  ## list_experiments

  @doc "System One experiments (Routing › Experiments), newest first."
  @spec list_experiments(args :: map(), context :: Context.t()) ::
          {:ok, map()} | {:error, String.t()}
  def list_experiments(args, %Context{scope: scope}) do
    with :ok <- area(scope, @routing, "Experiments are in Gateway › Routing") do
      campaigns = Campaigns.list()
      {page, next} = slice(campaigns, args)

      {:ok,
       %{
         source: "experiments",
         experiments:
           Enum.map(page, fn campaign ->
             %{
               id: campaign.id,
               profile: campaign.intent,
               phase: campaign.phase,
               phase_started_at: campaign.phase_started_at,
               stop_reason: campaign.stop_reason,
               created_at: campaign.inserted_at,
               config: Map.take(campaign.config || %{}, Map.keys(Campaigns.defaults()))
             }
           end),
         total: length(campaigns),
         next_offset: next,
         note:
           "Trials comparing a judge's choices with the routing it would replace. Starting, " <>
             "advancing or stopping one is done in Gateway › Routing › Experiments."
       }}
    end
  end

  ## Shared

  defp area(scope, slug, where) do
    if slug in Reach.settings_areas(scope),
      do: :ok,
      else: {:error, "#{where}, which your role does not open."}
  end

  defp host_visible(key, what) do
    if ManagedPolicy.visible?(key),
      do: :ok,
      else: {:error, "#{what} are managed by your host on this installation."}
  end

  defp slice(rows, args) do
    offset = Map.get(args, "offset", 0)
    limit = Map.get(args, "limit", 10)
    page = Enum.slice(rows, offset, limit)
    next = offset + length(page)
    {page, if(next < length(rows), do: next)}
  end
end
