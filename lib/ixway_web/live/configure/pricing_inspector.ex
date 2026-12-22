defmodule IxwayWeb.Configure.PricingInspector do
  @moduledoc """
  The Route inspector, Gateway › Routing › Activity
  (`IxwayWeb.RoutingLive`): pick a routing profile or one route and
  read how it is priced, the rate per meter with where each came from, the
  recent traffic split by pricing source, and the baseline's side. Nothing
  here is edited; for a reader who may edit prices, each source links to
  where it is in Settings › Model Pricing.

  How a route prices is the function settlement calls
  (`Ixway.Pricing.Basis`, through `Ixway.Pricing.RouteInspector`), so this
  page cannot describe a price settlement would not use.
  """

  use IxwayWeb, :html

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Pricing.RouteInspector
  alias Ixway.Query.Filter
  alias IxwayWeb.Configure.PricingChange
  alias IxwayWeb.{Drill, Filters, Metric, PricingNote, ProviderName, Terms}

  # The inspector keeps its own window (days, stored in the selection); its
  # labels are the shared short ones.
  defp windows,
    do: [
      {Filters.preset_label(:day), "1"},
      {Filters.preset_label(:week), "7"},
      {Filters.preset_label(:month), "30"}
    ]

  @doc "The inspector's selection when the page first opens."
  @spec defaults() :: map()
  def defaults, do: %{"mode" => "profile", "window" => "7"}

  @doc "Updates the inspector, resetting dependent choices when their parent changes."
  @spec select(selection :: map(), params :: map()) :: map()
  def select(selection, params) do
    next = Map.merge(selection, Map.take(params, ~w(mode profile backend model window)))

    case params["_target"] do
      [parent] when parent in ["mode", "profile"] -> Map.drop(next, ["backend", "model"])
      ["backend"] -> Map.delete(next, "model")
      _ -> next
    end
  end

  @doc "Everything the inspector shows for a selection."
  @spec load(selection :: map()) :: map()
  def load(selection) do
    profiles = RouteInspector.profiles()
    days = window_days(selection["window"])
    since = DateTime.add(DateTime.utc_now(), -days * 86_400)

    profile =
      Enum.find(profiles, &(&1.name == selection["profile"])) || List.first(profiles)

    {mode, routes} = listed(selection["mode"], profile)
    backends = Enum.uniq_by(routes, & &1.backend) |> Enum.map(& &1.backend)
    backend = Enum.find(backends, &(&1 == selection["backend"])) || List.first(backends)
    models = Enum.filter(routes, &(&1.backend == backend))
    selected = Enum.find(models, &(&1.model == selection["model"])) || List.first(models)

    %{
      mode: mode,
      window: Integer.to_string(days),
      profiles: profiles,
      profile: profile && profile.name,
      backend: backend,
      backends: backends,
      models: Enum.map(models, & &1.model),
      detail:
        selected &&
          detail(selected, profiles, mode, profile, RouteInspector.traffic([selected], since)),
      baseline: Registry.baseline()
    }
  end

  defp listed("route", _profile), do: {"route", RouteInspector.routes()}
  defp listed(_mode, nil), do: listed("route", nil)
  defp listed(_mode, profile), do: {"profile", Enum.uniq(profile.targets)}

  defp detail(target, profiles, mode, profile, traffic) do
    member = for p <- profiles, target in p.targets, do: p.name
    through = if mode == "profile", do: [profile.name], else: member

    paths =
      [RouteInspector.path(target, :by_name)] ++
        Enum.map(through, &RouteInspector.path(target, {:profile, &1}))

    %{
      target: target,
      key: RouteInspector.key(target),
      backend: backend(target.backend),
      profiles: member,
      paths: paths,
      tariff: Enum.find_value(paths, & &1.tariff),
      rates: RouteInspector.rates(target),
      traffic: Map.get(traffic, RouteInspector.key(target), RouteInspector.no_traffic())
    }
  end

  defp backend(id) do
    case Registry.backend(id) do
      {:ok, backend} -> backend
      :error -> nil
    end
  end

  defp window_days(window) when window in ~w(1 7 30), do: String.to_integer(window)
  defp window_days(_window), do: 7

  attr :inspector, :map, required: true

  attr :can_configure, :boolean,
    default: false,
    doc: "draw the links into Settings › Model Pricing"

  @doc "The Route inspector."
  @spec page(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page(assigns) do
    assigns = assign(assigns, windows: windows())

    ~H"""
    <section id="route-inspector" class="space-y-4 scroll-mt-16">
      <h2 class="text-lg font-semibold">Route inspector</h2>
      <form
        id="route-inspector-form"
        phx-change="inspect"
        aria-label="Route inspector filters"
        class="flex flex-wrap items-end gap-3 rounded-box border border-base-300 bg-base-100 px-4 py-3"
      >
        <Controls.segmented
          id="inspect-mode"
          name="mode"
          value={@inspector.mode}
          options={[{"Routing profile", "profile"}, {"Route", "route"}]}
          aria-label="Inspect"
        />
        <div :if={@inspector.mode == "profile"} class="w-full min-w-0 sm:w-64">
          <Controls.field_picker
            id="inspect-profile"
            name="profile"
            value={@inspector.profile}
            label="Routing profile"
            options={Enum.map(@inspector.profiles, &{&1.name, &1.name})}
          />
        </div>
        <div :if={@inspector.detail} class="w-full min-w-0 sm:w-56">
          <Controls.field_picker
            id="inspect-backend"
            name="backend"
            value={@inspector.backend}
            label="Backend"
            options={Enum.map(@inspector.backends, &{ProviderName.text(&1), &1})}
          />
        </div>
        <div :if={@inspector.detail} class="w-full min-w-0 sm:w-64">
          <Controls.field_picker
            id="inspect-model"
            name="model"
            value={@inspector.detail.target.model}
            label="Model"
            options={Enum.map(@inspector.models, &{&1, &1})}
          />
        </div>
        <Controls.segmented
          id="inspect-window"
          name="window"
          value={@inspector.window}
          options={@windows}
          aria-label="Window"
        />
      </form>

      <div :if={is_nil(@inspector.detail)} id="route-inspector-empty">
        <.empty_state reason={:none_yet} title="No routes yet">
          Add a provider in Providers &amp; Models; each model it serves is a route.
        </.empty_state>
      </div>

      <.route_detail
        :if={@inspector.detail}
        detail={@inspector.detail}
        baseline={@inspector.baseline}
        window={@inspector.window}
        can_configure={@can_configure}
      />
    </section>
    """
  end

  attr :detail, :map, required: true
  attr :baseline, :any, required: true
  attr :window, :string, required: true
  attr :can_configure, :boolean, required: true

  defp route_detail(assigns) do
    ~H"""
    <div id="route-inspector-detail" class="min-w-0 space-y-4">
      <div class="space-y-1">
        <h3 id="route-inspector-route" class="font-mono text-base font-semibold">
          {label(@detail.target)}
        </h3>
        <p class="text-xs text-muted">
          {facts(@detail)}
          <span :if={@detail.profiles != []}>
            · in {length(@detail.profiles)} routing {if length(@detail.profiles) == 1,
              do: "profile",
              else: "profiles"}
          </span>
        </p>
        <p id="route-inspector-share" class="text-sm tabular-nums">
          {share(@detail.traffic)} · {window_label(@window)}
        </p>
      </div>

      <.panel id="route-inspector-paths" title="Pricing Paths">
        <ul class="divide-y divide-base-300">
          <li
            :for={path <- @detail.paths}
            id={"inspect-path-" <> path_dom(path.path)}
            class="space-y-1 px-4 py-3"
            data-kind={path.kind}
          >
            <p class="text-xs text-muted">{path_name(path.path)}</p>
            <p class="text-sm">
              <span class={["badge badge-sm", badge(path.kind)]}>{path.label}</span>
            </p>
            <p class="text-sm text-base-content/80">{path.detail}</p>
            <p :if={@can_configure} class="flex flex-wrap gap-3 text-xs">
              <.link
                :if={path.kind in [:tariff_missing, :route_tariff_tokens]}
                id={"inspect-tariff-link-" <> path_dom(path.path)}
                navigate={tariff_href(path.kind, @detail.key)}
                class="link"
              >{if path.kind == :tariff_missing,
                do: "Add a route price",
                else: "Edit the route price"}</.link>
              <.link
                :if={path.kind == :unpriced_expected}
                navigate={IxwayWeb.Configure.area_path("providers")}
                class="link"
              >Declare hardware cost in Model specs</.link>
              <.link
                :if={path.kind in [:unpriced_expected, :price_table_unpriced]}
                navigate={IxwayWeb.Configure.tab_path("pricing", "prices") <> "#pricing-overrides"}
                class="link"
              >Add an override in Prices</.link>
            </p>
          </li>
        </ul>
      </.panel>

      <.panel
        id="route-inspector-rates"
        title="Current Rates"
        subtitle="per 1M tokens"
      >
        <:info label="About rates">The most specific scope wins when several rates match.</:info>
        <div class="ix-scroll-x overflow-x-auto" tabindex="0" role="region" aria-label="Current rates">
          <%!-- sort: none — meters in the table's fixed order --%>
          <%!-- drill: none — each row names where its rate is edited --%>
          <table id="route-inspector-rate-table" class="table table-sm">
            <thead>
              <tr>
                <th>Meter</th>
                <th class="text-right">Rate</th>
                <th>Source</th>
                <th>Scope</th>
                <th>Since</th>
                <th>Revision</th>
                <th>Edited in</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={rate <- @detail.rates} id={"rate-" <> rate.meter}>
                <td>{PricingChange.meter(rate.meter)}</td>
                <td class="is-num text-right tabular-nums">
                  {Metric.rate(rate.rate)}
                </td>
                <td :if={rate.rate}>
                  <span class="font-medium">{source_word(rate)}</span>{" "}
                  <span class="font-mono text-xs text-muted">{rate.source_ref}</span>
                </td>
                <td :if={rate.rate}>
                  {if rate.scope == :provider, do: "this provider", else: "any provider"}
                </td>
                <td :if={rate.rate} class="font-mono text-xs">{PricingChange.since(rate.since)}</td>
                <td :if={rate.rate} class="font-mono text-xs">
                  {if rate.row_id, do: "row #{short(rate.row_id)}", else: "Built-in"}
                </td>
                <td :if={rate.rate} class="text-xs">{edited_in(rate)}</td>
                <td :if={!rate.rate} colspan="5" class="text-xs text-muted">
                  no rate
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <details
          :for={rate <- Enum.filter(@detail.rates, &(&1.outranked != []))}
          id={"outranked-" <> rate.meter}
          class="border-t border-base-300 px-4 py-2 text-xs"
        >
          <summary class="cursor-pointer">
            {PricingChange.meter(rate.meter)} outranks {length(rate.outranked)} {if length(
                                                                                      rate.outranked
                                                                                    ) == 1,
                                                                                    do: "row",
                                                                                    else: "rows"}. Show outranked rows
          </summary>
          <ul class="mt-1 space-y-0.5">
            <li :for={row <- rate.outranked}>
              {String.capitalize(provenance_word(row.provenance))} {Metric.rate(row.rate)} at {if row.scope ==
                                                                                                    :provider,
                                                                                                  do:
                                                                                                    "this provider",
                                                                                                  else:
                                                                                                    "any provider"}
              <span :if={row.source_ref} class="font-mono text-muted">{row.source_ref}</span>
            </li>
          </ul>
        </details>
        <p class="border-t border-base-300 px-4 py-2 text-xs text-muted">
          A meter with no rate makes the whole request unpriced.
        </p>
      </.panel>

      <.panel :if={@detail.tariff} id="route-inspector-tariff" title="Route Price">
        <p class="px-4 py-2 text-sm">
          {tariff_coverage(@detail.tariff)} · source
          <span class="font-mono text-xs">{@detail.tariff["source"]}</span>
          · revision <span class="font-mono text-xs">{short(@detail.tariff["revision"])}</span>
          · since {@detail.tariff["effective_from"]}
        </p>
      </.panel>

      <.panel
        id="route-inspector-traffic"
        title={"Recent Traffic · " <> window_label(@window)}
      >
        <div class="grid gap-3 p-4 sm:grid-cols-2 lg:grid-cols-4">
          <%!-- drill: none — figures for the route shown; its requests open from the link below --%>
          <.stat label="Requests">{delimit(@detail.traffic.requests)}</.stat>
          <%!-- drill: none — figures for the route shown; its requests open from the link below --%>
          <.stat id="route-inspector-priced" label="Priced" hint={spend(@detail.traffic.spend)}>
            {delimit(@detail.traffic.priced)}
            <:info label="About priced">
              Requests priced by a declared rate. Requests the pricing policy costed are counted beside them.
            </:info>
          </.stat>
          <%!-- drill: none — figures for the route shown; its requests open from the link below --%>
          <.stat
            id="route-inspector-policy"
            label="By pricing policy"
            hint={policy_hint(@detail.traffic)}
          >
            {delimit(@detail.traffic.policy)}
          </.stat>
          <.stat label="Unpriced" hint="counted, never $0">
            {delimit(@detail.traffic.unpriced)}
          </.stat>
        </div>
        <div :if={@detail.traffic.split != []} class="px-4 pb-3">
          <IxwayWeb.Charts.donut
            id="route-inspector-split"
            rows={Enum.map(@detail.traffic.split, &%{label: &1.label, value: &1.requests})}
            unit={:count}
            center
            caption="requests"
            label="Requests by how each was priced"
          />
        </div>
        <p :if={@detail.traffic.unpriced > 0} class="px-4 pb-3 text-sm">
          <.link
            id="route-inspector-unpriced"
            navigate={unpriced_href(@detail.target)}
            class="link"
          >Open the {delimit(@detail.traffic.unpriced)} unpriced requests →</.link>
        </p>
      </.panel>

      <.panel id="route-inspector-baseline" title="Savings Baseline">
        <:actions :if={@can_configure}>
          <.link
            navigate={IxwayWeb.Configure.tab_path("pricing", "baseline")}
            class="btn btn-ghost btn-xs"
          >Edit the baseline</.link>
        </:actions>
        <div :if={is_nil(@baseline)} class="px-4 py-3 text-sm">
          No baseline is declared, so savings read as unknown, not zero.
        </div>
        <div :if={@baseline} class="space-y-3 p-4">
          <p class="text-sm">
            Re-priced at {baseline_name(@baseline)}'s rates, meter for meter.
            <span class="text-xs text-muted">{declared(@baseline)}</span>
          </p>
          <div class="grid gap-3 sm:grid-cols-3">
            <%!-- drill: none — figures for the route shown; its requests open from the link below --%>
            <.stat label="Baseline cost · priced">
              {spend(@detail.traffic.baseline_priced)}
            </.stat>
            <.stat label={Terms.measure(:spend)}><.money amount={@detail.traffic.spend} /></.stat>
            <%!-- drill: none — figures for the route shown; its requests open from the link below --%>
            <.stat label={Terms.measure(:saved)}><.money amount={@detail.traffic.saving} /></.stat>
          </div>
          <p :if={@detail.traffic.policy > 0} id="route-inspector-policy-saving" class="text-xs">
            {delimit(@detail.traffic.policy)} more by pricing policy: baseline cost {spend(
              @detail.traffic.baseline_policy
            )}, no saving.
          </p>
          <p :if={@detail.traffic.unpriced > 0} id="route-inspector-unpriced-saving" class="text-xs">
            {delimit(@detail.traffic.unpriced)} more: baseline cost {spend(
              @detail.traffic.baseline_unpriced
            )}, no saving (both sides must be priced).
          </p>
        </div>
      </.panel>

      <PricingNote.note id="route-inspector-pricing-note" />
    </div>
    """
  end

  defp label(%{backend: backend, model: model}), do: ProviderName.text(backend) <> " / " <> model

  # Prices opens the tariff dialog from the address (`PricingArea.open_tariff/2`).
  defp tariff_href(kind, route) do
    action = if kind == :tariff_missing, do: "new", else: "edit"

    IxwayWeb.Configure.tab_path("pricing", "prices", tariff: action, route: route) <>
      "#route-tariffs"
  end

  defp dom(key), do: Base.url_encode64(key, padding: false)

  defp path_dom(:by_name), do: "name"
  defp path_dom({:profile, name}), do: "profile-" <> dom(name)

  defp path_name(:by_name), do: "Called by its model name"
  defp path_name({:profile, name}), do: "Through " <> name

  defp badge(kind) when kind in [:price_table, :route_tariff, :hardware], do: "ix-badge-ok"

  defp badge(kind) when kind in [:tariff_missing, :route_tariff_tokens, :price_table_unpriced],
    do: "ix-badge-warn"

  defp badge(_kind), do: "ix-badge-neutral"

  defp share(%{requests: 0}), do: "— no traffic"

  defp share(%{requests: requests, priced: priced}),
    do: "#{percent_of(priced, requests)} priced"

  defp window_label("1"), do: Filters.preset_label(:day)
  defp window_label("30"), do: Filters.preset_label(:month)
  defp window_label(_days), do: Filters.preset_label(:week)

  defp facts(%{backend: nil}), do: "not a configured provider"

  defp facts(%{backend: backend}) do
    [
      backend.provider && to_string(backend.provider),
      backend.dialect && "#{backend.dialect} format",
      if(Backend.local?(backend), do: "self-hosted", else: "cloud")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp source_word(%{provenance: "catalog", source_ref: "tariff:" <> _}), do: "Price feed"
  defp source_word(%{provenance: provenance}), do: String.capitalize(provenance_word(provenance))

  defp provenance_word("catalog"), do: "catalogue"
  defp provenance_word(other), do: other

  defp edited_in(%{provenance: "catalog", source_ref: "tariff:" <> _}), do: "Prices › Price Feeds"
  defp edited_in(%{provenance: "catalog"}), do: "Refresh provider pricing"
  defp edited_in(%{provenance: "amortized"}), do: "Providers & Models"
  defp edited_in(_rate), do: "Prices › Overrides"

  defp tariff_coverage(%{"coverage" => "request"}), do: "Whole request"
  defp tariff_coverage(_tariff), do: "Tokens only"

  defp short(nil), do: "—"
  defp short(id) when is_binary(id) and byte_size(id) > 12, do: String.slice(id, 0, 8) <> "…"
  defp short(id), do: to_string(id)

  defp spend(nil), do: "—"
  defp spend(amount), do: Metric.money(amount)

  # What the policy side holds: the estimate it supplied (never an invoice)
  # and how many requests it priced at $0.00.
  defp policy_hint(%{policy: 0}), do: "none"

  defp policy_hint(traffic) do
    [
      traffic.estimated > 0 && "#{spend(traffic.estimated_spend)} estimated, not billed",
      traffic.policy_zero > 0 && "#{delimit(traffic.policy_zero)} at $0.00"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp baseline_name(%{backend: backend, model: model}) when is_binary(backend),
    do: backend <> " / " <> model

  defp baseline_name(%{model: model}), do: model

  defp declared(baseline) do
    [
      baseline.effective_from && "Declared " <> PricingChange.since(baseline.effective_from),
      baseline.ref && "reference " <> baseline.ref,
      if(baseline.monthly_cap_usd,
        do: "cap " <> Metric.money(baseline.monthly_cap_usd),
        else: "no cap"
      ),
      if(baseline.backend,
        do: "at #{baseline.backend}'s rates",
        else: "at rates for any provider only"
      )
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(" · ")
  end

  defp unpriced_href(target) do
    Filter.new(:requests)
    |> Filter.put({:model, :eq, target.model})
    |> Filter.put({:backend, :eq, target.backend})
    |> Filter.put({:unpriced, :eq, true})
    |> then(&Drill.to({:requests, &1}, %{via: :settings}))
  end
end
