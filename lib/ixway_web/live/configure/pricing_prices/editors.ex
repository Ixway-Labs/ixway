defmodule IxwayWeb.Configure.PricingPrices.Editors do
  @moduledoc "Route tariff proposals and model price overrides staged for pricing review."

  use IxwayWeb, :html

  alias Ixway.Economics.Tariffs
  alias Ixway.Operator.RouteTariffs
  alias Ixway.Pricing.PriceRow
  alias Ixway.Query.Filter
  alias IxwayWeb.Configure.{PricingChange, Review}

  alias IxwayWeb.{DashboardMetrics, Drill, Filters, Metric, ProviderName}

  attr :prices, :map, required: true
  attr :forms, :map, required: true
  attr :staged, :map, required: true
  attr :locked_reason, :string, default: nil

  @doc "Renders route rates and import options with the staged tariff proposal."
  @spec tariffs(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tariffs(assigns) do
    form = assigns.forms.tariff

    assigns =
      assign(assigns,
        tariff_form: to_form(form, as: :tariff),
        advanced?: form["mode"] == "advanced",
        will_write: will_write(form),
        long?: form["long"] == "true" or form["threshold"] not in [nil, ""]
      )

    ~H"""
    <.panel id="setting-pricing-tariffs" title="Route Prices" subtitle="reviewed rates per route">
      <:actions>
        <Controls.add_button
          id="route-tariff-add"
          label="Add route price"
          click="pricing_add"
          values={%{form: "tariff"}}
          disabled={not is_nil(@locked_reason)}
        />
      </:actions>
      <div id="route-tariffs" class="space-y-3 pb-3">
        <p class="px-4 pt-3 text-sm text-muted">
          Reviewed rates for one provider and model, used when a routing profile reaches it, and for quotes.
          <.link href={Ixway.Docs.url("pricing#route-tariffs")} target="_blank" class="link">Route prices</.link>
        </p>
        <div :if={@prices.tariffs != []} class="ix-scroll-x overflow-x-auto">
          <%!-- sort: none — by route, as stored --%>
          <table id="route-tariffs-table" class="table table-sm">
            <thead>
              <tr>
                <th>Route</th><th>Covers</th><th>Source</th><th>Revision</th><th>Since</th><th class="text-right">
                  Priced · {Filters.preset_label(:week)}
                </th><th><span class="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @prices.tariffs} id={"tariff-" <> dom(row.key)}>
                <td class="font-mono text-xs">
                  <span
                    :for={label <- List.wrap(route_provider(row.key))}
                    class="block font-sans text-muted"
                    data-provider-label
                  >
                    {label}
                  </span>
                  <a
                    id={"tariff-open-" <> dom(row.key)}
                    href="#"
                    data-row-link
                    phx-click="tariff_edit"
                    phx-value-route={row.key}
                    class="link link-hover"
                  >{Tariffs.label(row.key)}</a>
                </td>
                <td>{covers(row.tariff)}</td>
                <td class="text-xs">{row.tariff["source"]}</td>
                <td class="font-mono text-xs">{short(row.tariff["revision"])}</td>
                <td class="font-mono text-xs">{since_text(row.tariff["effective_from"])}</td>
                <td class="text-right text-xs">{priced(row)}</td>
                <td class="whitespace-nowrap text-right">
                  <span :if={Map.has_key?(@staged, row.key)} class="ix-tag is-changed">unsaved</span>
                  <Controls.row_menu
                    id={"tariff-#{dom(row.key)}-menu"}
                    label={"Actions for route price #{Tariffs.label(row.key)}"}
                    class="inline-block align-middle"
                  >
                    <:item
                      id={"tariff-edit-" <> dom(row.key)}
                      label="Edit"
                      icon="hero-pencil-square"
                      click="tariff_edit"
                      values={%{route: row.key}}
                    />
                    <:item
                      :if={not @prices.hosted}
                      id={"tariff-delete-" <> dom(row.key)}
                      label="Delete"
                      icon="hero-trash"
                      danger
                      click="delete_tariff"
                      values={%{route: row.key, revision: row.tariff["revision"]}}
                      disabled={not is_nil(@locked_reason)}
                    />
                  </Controls.row_menu>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={@prices.tariffs == []} id="route-tariffs-empty" class="px-4 text-sm text-muted">
          No route prices.
        </p>

        <div id="tariff-profile-rule" class="mx-4 rounded-box border border-base-300 p-3 text-sm">
          <p>
            ↷ When one model has a route price, other cloud models in its profile need one too.
            <strong>Without it, their requests settle unpriced.</strong>
          </p>
          <p :if={@prices.missing != []} id="tariff-missing" class="mt-1">
            Missing now: <span :for={{m, i} <- Enum.with_index(@prices.missing)}>{if i > 0, do: "; "}<span class="font-mono text-xs">{Tariffs.label(m.target)}</span> in {m.profile}</span>.
            <.link navigate={~p"/routing" <> "#route-inspector"} class="link">Route inspector</.link>
          </p>
        </div>
        <p
          :if={@forms.tariff_message && !@forms.tariff_open}
          id="tariff-message"
          role="status"
          class="px-4 text-sm"
        >
          {@forms.tariff_message}
        </p>
      </div>

      <IxwayWeb.DashboardComponents.editor_surface
        :if={@forms.tariff_open}
        id="route-tariff-dialog"
        title={
          if @forms.tariff_editing,
            do: "Edit " <> Tariffs.label(@forms.tariff_editing),
            else: "Add a Route Price"
        }
        cancel={JS.push("pricing_cancel", value: %{form: "tariff"})}
      >
        <.form
          for={@tariff_form}
          id="route-tariff-form"
          phx-change="tariff_change"
          phx-submit="stage_tariff"
          class="grid gap-3 sm:grid-cols-2"
        >
          <div class="sm:col-span-2">
            <Controls.field_picker
              field={@tariff_form[:target]}
              label="Route"
              options={@prices.targets}
              prompt="Choose a route"
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <input type="hidden" name="tariff[mode]" value={@tariff_form[:mode].value} />
          <div :if={!@advanced?} class="contents">
            <.input
              field={@tariff_form[:source]}
              label="Source"
              placeholder="contract or published page"
              disabled={not is_nil(@locked_reason)}
            />
            <.input
              field={@tariff_form[:effective_from]}
              label="In force from (UTC)"
              disabled={not is_nil(@locked_reason)}
            />
            <div class="ix-field sm:col-span-2">
              <span class="label">Covers</span>
              <Controls.segmented
                id="tariff-coverage"
                name="tariff[coverage]"
                value={@tariff_form[:coverage].value}
                options={[{"Tokens only", "tokens"}, {"Whole request", "request"}]}
                aria-label="Covers"
                disabled={not is_nil(@locked_reason)}
              />
              <span class="text-xs text-muted">
                <span><strong>Whole request</strong>
                confirms these rates cover every charge. <strong>Tokens only</strong>
                records token costs without a request total.{" "}</span>
                <span>Requests with tools, images or another service tier stay estimates either way.</span>
              </span>
            </div>
            <div
              :for={
                {meter, label} <- [
                  {"input", "Input"},
                  {"output", "Output"},
                  {"cache_read", "Cache read"}
                ]
              }
              class="ix-field"
            >
              <label class="label" for={"tariff-" <> meter}>{label} · per 1M tokens</label>
              <Controls.money
                id={"tariff-" <> meter}
                name={"tariff[#{meter}]"}
                value={@tariff_form[String.to_atom(meter)].value}
                disabled={not is_nil(@locked_reason)}
              />
            </div>
            <div class="ix-field sm:col-span-2">
              <Controls.toggle
                id="tariff-long"
                name="tariff[long]"
                checked={@long?}
                label="Long requests"
                disabled={not is_nil(@locked_reason)}
              />
              <span class="text-xs text-muted">Enable to apply different rates to the entire request above your input threshold.</span>
            </div>
            <div :if={@long?} class="contents">
              <.input
                field={@tariff_form[:threshold]}
                label="Above input tokens"
                inputmode="numeric"
                disabled={not is_nil(@locked_reason)}
              />
              <div
                :for={
                  {meter, label} <- [
                    {"long_input", "Input"},
                    {"long_output", "Output"},
                    {"long_cache_read", "Cache read"}
                  ]
                }
                class="ix-field"
              >
                <label class="label" for={"tariff-" <> meter}>Above it: {label} · per 1M</label>
                <Controls.money
                  id={"tariff-" <> meter}
                  name={"tariff[#{meter}]"}
                  value={@tariff_form[String.to_atom(meter)].value}
                  disabled={not is_nil(@locked_reason)}
                />
              </div>
            </div>
          </div>
          <details id="tariff-json" class="sm:col-span-2" open={@advanced?}>
            <summary class="cursor-pointer text-sm">Import or export as JSON</summary>
            <div class="mt-2 space-y-2">
              <button
                type="button"
                class="btn btn-ghost btn-xs"
                phx-click="tariff_mode"
                phx-value-mode={if @advanced?, do: "guided", else: "advanced"}
                id="tariff-mode"
              >
                {if @advanced?, do: "Back to the form", else: "Edit as JSON"}
              </button>
              <.input
                :if={@advanced?}
                field={@tariff_form[:advanced]}
                type="textarea"
                label="Complete route price document"
                rows="12"
                disabled={not is_nil(@locked_reason)}
              />
            </div>
          </details>
          <p id="route-tariff-effective" class="sm:col-span-2 font-mono text-xs">
            Will write: {@will_write}
          </p>
          <p
            :if={@forms.tariff_message}
            id="tariff-message"
            role="status"
            class="sm:col-span-2 text-sm"
          >
            {@forms.tariff_message}
          </p>
          <div class="sm:col-span-2 flex flex-wrap gap-2">
            <button
              id="tariff-stage"
              class="btn btn-sm"
              disabled={not is_nil(@locked_reason) or not @prices.can_propose}
            >
              {if @prices.hosted, do: "Stage proposal", else: "Stage route price"}
            </button>
            <button
              :if={match?({:ok, _}, @forms.tariff_catalog)}
              id="route-catalog-import"
              type="button"
              class="btn btn-ghost btn-sm"
              phx-click="tariff_import"
            >Load the catalogue's proposal</button>
          </div>
        </.form>
      </IxwayWeb.DashboardComponents.editor_surface>
    </.panel>
    """
  end

  attr :overrides, :list, required: true
  attr :closed, :list, required: true
  attr :staged, :list, required: true
  attr :form, :map, required: true
  attr :open, :boolean, required: true
  attr :editing, :string, default: nil
  attr :preview, :any, required: true
  attr :backends, :list, required: true
  attr :local_policy, :atom, required: true, doc: "the `pricing.local_tokens` policy in force"
  attr :locked_reason, :string, default: nil

  @doc "Shows current and historical price overrides and previews a staged edit."
  @spec overrides(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def overrides(assigns) do
    ~H"""
    <.panel id="pricing-overrides" title="Overrides" subtitle="your rates in the price table">
      <:actions>
        <Controls.add_button
          id="override-add"
          label="Add override"
          click="pricing_add"
          values={%{form: "override"}}
          disabled={not is_nil(@locked_reason)}
        />
      </:actions>
      <p class="px-4 pt-3 text-sm text-muted">
        <span id="overrides-local-policy">
          Without a declared rate, local tokens are {Ixway.Pricing.UndeclaredPrice.describe(
            :local,
            @local_policy
          )}.
        </span>
        Set provider rates for electricity and hardware depreciation.
        <.link href={Ixway.Docs.url("pricing#overrides")} target="_blank" class="link">Price overrides</.link>
      </p>
      <div class="ix-scroll-x overflow-x-auto">
        <%!-- sort: none — newest first, staged rows on top --%>
        <table id="settings-overrides" class="table table-sm">
          <thead>
            <tr>
              <th>Model</th><th>Meter</th><th class="text-right">Rate · per 1M</th><th>Kind</th><th>
                Provider
              </th><th>Source</th><th>Since</th><th class="text-right">
                Requests · {Filters.preset_label(:week)}
              </th><th>
                <span class="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody>
            <tr :for={change <- @staged} id={"staged-" <> Review.object_dom(change.key)} data-dirty>
              <td class="font-mono text-xs">{change.payload.row.pattern}</td>
              <td>{PricingChange.meter(change.payload.row.usage_type)}</td>
              <td class="is-num text-right">{Metric.rate(change.payload.row.usd_per_million)}</td>
              <td>{String.capitalize(change.payload.row.provenance)}</td>
              <td class="text-xs"><.provider backend={change.payload.row.backend_id} /></td>
              <td class="text-xs">{change.payload.row.source_ref}</td>
              <td><span class="ix-tag is-changed">unsaved</span></td>
              <td></td>
              <td></td>
            </tr>
            <tr :for={row <- @overrides} id={"override-#{row.id}"}>
              <td class="font-mono text-xs">
                <a
                  id={"override-#{row.id}-open"}
                  href="#"
                  data-row-link
                  phx-click="override_edit"
                  phx-value-id={row.id}
                  class="link link-hover"
                >{row.pattern}</a>
              </td>
              <td>{PricingChange.meter(row.usage_type)}</td>
              <td class="is-num text-right">{Metric.rate(row.usd_per_million)}</td>
              <td>{String.capitalize(row.provenance)}</td>
              <td class="text-xs"><.provider backend={row.backend_id} /></td>
              <td class="text-xs">{row.source_ref}</td>
              <td class="font-mono text-xs">{PricingChange.since(row.effective_from)}</td>
              <td class="text-right text-xs tabular-nums">
                {if row.used > 0, do: "✓ #{delimit(row.used)} requests", else: "↷ 0"}
              </td>
              <td class="text-right">
                <Controls.row_menu
                  id={"override-#{row.id}-menu"}
                  label={"Actions for override #{row.pattern}"}
                >
                  <:item
                    id={"override-edit-#{row.id}"}
                    label="Edit"
                    icon="hero-pencil-square"
                    click="override_edit"
                    values={%{id: row.id}}
                  />
                  <%!--
                    A pattern names the models it prices: exact, or a prefix
                    glob (`claude-*`), which is how `Ixway.Pricing.Table` reads
                    one. The ledger by that model (and the row's provider) is
                    the row's blast radius; any other shape of pattern is inert.
                  --%>
                  <:item
                    :if={href = override_href(row)}
                    id={"override-#{row.id}-requests"}
                    label="View requests"
                    icon="hero-magnifying-glass"
                    navigate={href}
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p
        :if={@overrides == [] and @staged == []}
        id="overrides-empty"
        class="px-4 py-2 text-sm text-muted"
      >
        No custom rates yet.
      </p>

      <IxwayWeb.DashboardComponents.editor_surface
        :if={@open}
        id="override-dialog"
        title={if @editing, do: "Replace " <> @editing, else: "Add an Override"}
        cancel={JS.push("pricing_cancel", value: %{form: "override"})}
      >
        <.form
          for={%{}}
          as={:price}
          id="add-price-form"
          phx-change="draft_override"
          phx-submit="stage_override"
          class="grid gap-3 sm:grid-cols-3"
        >
          <label class="ix-field" for="price-pattern">
            <span class="label">Model or prefix*</span>
            <input
              id="price-pattern"
              name="price[pattern]"
              value={@form["pattern"]}
              placeholder="claude-*"
              class="input input-sm w-full font-mono"
              disabled={not is_nil(@locked_reason)}
            />
          </label>
          <div class="ix-field">
            <Controls.field_picker
              id="price-usage-type"
              name="price[usage_type]"
              value={@form["usage_type"]}
              label="Meter"
              options={Enum.map(PriceRow.usage_types(), &{PricingChange.meter(&1), &1})}
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <div class="ix-field">
            <label class="label" for="price-rate">Rate · per 1M</label>
            <Controls.money
              id="price-rate"
              name="price[usd_per_million]"
              value={@form["usd_per_million"]}
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <div class="ix-field">
            <span class="label">Kind</span>
            <Controls.segmented
              id="price-provenance"
              name="price[provenance]"
              value={@form["provenance"]}
              options={[{"Override", "override"}, {"Negotiated", "negotiated"}]}
              aria-label="Kind"
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <div class="ix-field">
            <Controls.field_picker
              id="price-backend"
              name="price[backend_id]"
              value={@form["backend_id"] || ""}
              label="Provider"
              options={[{"any provider", ""} | Enum.map(@backends, &{ProviderName.text(&1), &1})]}
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <label class="ix-field" for="price-source">
            <span class="label">Source <span class="text-muted">required</span></span>
            <input
              id="price-source"
              name="price[source_ref]"
              value={@form["source_ref"]}
              placeholder="contract-42"
              class="input input-sm w-full"
              disabled={not is_nil(@locked_reason)}
            />
          </label>
          <div class="sm:col-span-3 space-y-1 text-sm">
            <p class="text-xs text-muted">
              Takes effect when saved, and closes the rate it replaces at that moment.
            </p>
            <p :if={is_map(@preview) && @preview.replaces} id="override-replaces">
              ↷ Replaces {@preview.replaces}
            </p>
            <p :if={@preview && is_map(@preview)} id="override-wins">
              <%= if @preview.wins == [] do %>
                ↷ Wins for no route: a more specific row outranks it.
              <% else %>
                ✓ wins for {Enum.map_join(@preview.wins, ", ", &(&1.backend <> " / " <> &1.model))}
              <% end %>
            </p>
            <p :if={@preview && is_map(@preview) && @preview.missing} id="override-missing">
              ↷ Add an {@preview.missing} rate too. A request that uses a meter with no rate stays unpriced.
            </p>
            <p :if={is_binary(@preview)} id="override-error" role="alert" class="text-error">
              {@preview}
            </p>
          </div>
          <div class="sm:col-span-3">
            <button id="override-stage" class="btn btn-sm" disabled={not is_nil(@locked_reason)}>Stage override</button>
          </div>
        </.form>
      </IxwayWeb.DashboardComponents.editor_surface>

      <details
        :if={@closed != []}
        id="closed-overrides"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <summary class="cursor-pointer">
          Rows are never edited in place. Show {length(@closed)} closed rows
        </summary>
        <ul class="mt-2 space-y-1 text-xs">
          <li :for={row <- @closed} id={"closed-#{row.id}"}>
            <span id={"override-#{row.id}"} class="font-mono">{row.pattern}</span> {PricingChange.meter(
              row.usage_type
            )} {Metric.rate(row.usd_per_million)} · {row.provenance} · {row.backend_id ||
              "any provider"} · {PricingChange.since(row.effective_from)} to {PricingChange.since(
              row.effective_to
            )}
          </li>
        </ul>
      </details>
    </.panel>
    """
  end

  defp dom(key), do: Base.url_encode64(key, padding: false)

  # The requests a price row's pattern names. Exact patterns match one
  # model; a trailing `*` is the one wildcard the table honours, and reads as
  # a prefix; anything else has no ledger spelling.
  attr :backend, :string, default: nil

  defp provider(%{backend: nil} = assigns), do: ~H"any provider"

  defp provider(assigns) do
    ~H"""
    <ProviderName.name backend={@backend} class="flex flex-col" />
    """
  end

  # The label of the provider a route tariff's key names, or nil.
  defp route_provider(key) do
    case Jason.decode(key) do
      {:ok, [backend, _model]} -> ProviderName.label(backend)
      _other -> nil
    end
  end

  defp override_href(%{pattern: pattern, backend_id: backend_id}) do
    prefix = String.trim_trailing(pattern, "*")

    model_leaf =
      cond do
        not String.contains?(pattern, "*") -> {:model, :eq, pattern}
        not String.contains?(prefix, "*") -> {:model, :starts_with, prefix}
        true -> nil
      end

    if model_leaf do
      Filter.new(:requests)
      |> Filter.put(model_leaf)
      |> then(&if(backend_id, do: Filter.put(&1, {:backend, :eq, backend_id}), else: &1))
      |> then(&Drill.to({:requests, &1}, %{via: :settings}))
    end
  end

  defp covers(%{"coverage" => "request"}), do: "Whole request"
  defp covers(_tariff), do: "Tokens only"

  defp priced(%{tariff: %{"coverage" => coverage}, traffic: %{requests: 0}}),
    do: if(coverage == "request", do: "— no traffic", else: "↷ no request total")

  defp priced(%{traffic: %{requests: requests, priced: priced}} = row) do
    share = DashboardMetrics.percent_of(priced, requests)
    tail = if row.tariff["coverage"] == "request", do: "", else: " · no request total"
    if priced == requests, do: "✓ #{share}", else: "↷ #{share}#{tail}"
  end

  defp short(nil), do: "—"
  defp short(rev) when is_binary(rev), do: String.slice(rev, 0, 8)

  defp since_text(nil), do: "—"

  defp since_text(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> PricingChange.since(at)
      _ -> iso
    end
  end

  defp will_write(form) do
    case {RouteTariffs.proposal(form), form["coverage"]} do
      {{:ok, tariff}, _coverage} -> RouteTariffs.summary(tariff)
      {_error, coverage} when coverage in [nil, ""] -> "choose what the rates cover"
      _ -> "—"
    end
  end
end
