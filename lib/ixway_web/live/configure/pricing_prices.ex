defmodule IxwayWeb.Configure.PricingPrices do
  @moduledoc """
  Settings › Model Pricing › Prices: every rate a request can be priced at and
  where it came from. The provider catalogue and price feeds fill the price
  table, overrides sit above them, and route tariffs price requests that
  reach a model through a routing profile.

  Finance owns the whole page. Every change stages into the page's review
  (`IxwayWeb.Configure.Review`): an override, a route
  tariff or Refresh provider pricing as an object change
  (`IxwayWeb.Configure.PricingChange`), a price feed as a value of
  `routing.tariff_sources`. Nothing here saves on its own.
  """

  use IxwayWeb, :html

  import Ecto.Query
  import IxwayWeb.Configure.PricingPrices.Editors
  alias Ixway.Access
  alias Ixway.Billing.{Authority, Governance}
  alias Ixway.Catalogue.Snapshots
  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.{BillingPolicy, Registry}
  alias Ixway.Operator.{Operation, Operations, RouteTariffs, Settings}
  alias Ixway.Pricing.{CatalogRates, Overrides, PriceRow, Refresh, RouteInspector, Seeder, Table}
  alias Ixway.Repo
  alias Ixway.Routing.ControlState
  alias IxwayWeb.Configure.{PricingChange, Save}
  alias IxwayWeb.{PricingNote, ProviderName, TimeText}

  @feeds "routing.tariff_sources"
  @adapters [
    {"Windows", "windows"},
    {"Weekly", "weekly"},
    {"OpenRouter", "openrouter"},
    {"LiteLLM", "litellm"}
  ]
  @week 7 * 86_400

  # ── Loading ─────────────────────────────────────────────────────────────

  @doc """
  The page's forms when it first opens. Each editor is closed (`*_open`)
  until Add or Edit opens it in a dialog.
  """
  @spec forms() :: map()
  def forms,
    do: %{
      override: %{"usage_type" => "input", "provenance" => "override", "backend_id" => ""},
      override_preview: nil,
      override_editing: nil,
      override_open: false,
      tariff: RouteTariffs.defaults(),
      tariff_catalog: nil,
      tariff_editing: nil,
      tariff_message: nil,
      tariff_open: false,
      feed: blank_feed(),
      feed_editing: nil,
      feed_error: nil,
      feed_open: false,
      preview: nil
    }

  @doc "The add form's params for a stored override row: Edit stages its replacement."
  @spec override_params(row :: map()) :: map()
  def override_params(row),
    do: %{
      "pattern" => row.pattern,
      "usage_type" => row.usage_type,
      "usd_per_million" => to_string(row.usd_per_million),
      "provenance" => row.provenance,
      "backend_id" => row.backend_id || "",
      "source_ref" => row.source_ref || ""
    }

  @doc "What the page reads, for `scope`."
  @spec load(scope :: term()) :: map()
  def load(scope) do
    hosted = Authority.hosted?()
    actor = scope.user && Authority.user(scope.user.id)

    financial_scope =
      if hosted, do: List.first(Authority.scopes(actor)), else: BillingPolicy.scope(nil)

    since = DateTime.add(DateTime.utc_now(), -@week)
    tariffs = if financial_scope, do: Enum.sort(Tariffs.all(financial_scope)), else: []
    {open, closed} = overrides()

    %{
      hosted: hosted,
      # Price approvals is linked only where it has something to show: hosted
      # route-price proposals, or documents this installation already holds
      # (ADR-0303).
      price_approvals?:
        (hosted or Governance.any?()) and
          IxwayWeb.AccessPolicy.discoverable?(IxwayWeb.BillingLive, scope),
      financial_scope: financial_scope,
      can_propose: not hosted or Authority.allowed?(actor, financial_scope, "propose"),
      refresh: refresh_state(scope),
      gateway?: Access.allowed?(scope, :configure_gateway),
      catalogue: catalogue(),
      feeds: feeds(),
      feeds_revision: setting_revision(@feeds),
      # Read with the page, so the note follows a policy saved here.
      policies: PricingNote.policies(),
      tariffs: tariff_rows(tariffs, since),
      missing: missing_tariffs(Map.new(tariffs)),
      targets: Enum.map(RouteTariffs.targets(), &{Tariffs.label(&1), Tariffs.key(&1)}),
      overrides: with_used(open, since),
      closed: closed,
      backends: Enum.map(Registry.backends(), & &1.id)
    }
  end

  defp setting_revision(key),
    do: Enum.find_value(Settings.catalog(), &(&1.key == key && &1.revision))

  defp refresh_state(scope) do
    cond do
      Ixway.ManagedPolicy.operation_write("pricing_seed") != :ok ->
        {:disabled, "Managed by your host."}

      not Enum.any?(Operations.actions("pricing_seed"), &Access.allowed?(scope, &1)) ->
        {:disabled, "Needs the pricing or maintenance permission, and a current sign-in."}

      true ->
        :enabled
    end
  end

  defp catalogue do
    now = DateTime.utc_now()

    rates =
      Repo.one(
        from p in PriceRow,
          where: p.provenance == "catalog" and p.effective_from <= ^now,
          where: is_nil(p.effective_to) or p.effective_to > ^now,
          where: not like(p.source_ref, "tariff:%") or is_nil(p.source_ref),
          select: %{
            rates: count(p.id),
            models: count(p.pattern, :distinct),
            providers: count(p.backend_id, :distinct)
          }
      )

    last =
      Repo.one(
        from o in Operation,
          where: o.kind == "pricing_seed" and o.status == "succeeded",
          where: fragment("coalesce((?->>'dry_run')::boolean, false) = false", o.params),
          order_by: [desc: o.finished_at],
          limit: 1,
          preload: [:requested_by]
      )

    %{
      rates: rates,
      last: last,
      published: Snapshots.active().source_generated_at,
      updates: Application.get_env(:ixway, :catalogue_updates, true),
      automatic: Refresh.writable?() == :ok
    }
  end

  defp feeds do
    sources = Settings.value!(@feeds)

    states =
      Repo.all(
        from s in ControlState,
          where: s.id in ^Enum.map(Map.keys(sources), &("tariff:" <> &1)),
          select: {s.id, s.document}
      )
      |> Map.new()

    for {id, source} <- Enum.sort(sources) do
      state = states["tariff:" <> id] || %{}
      good_until = good_until(state["row_ids"] || [])

      %{
        id: id,
        source: source,
        fetched_at: state["observed_at"] && DateTime.from_unix!(state["observed_at"]),
        good_until: good_until
      }
    end
  end

  defp good_until([]), do: nil

  defp good_until(ids),
    do: Repo.one(from p in PriceRow, where: p.id in ^ids, select: max(p.effective_to))

  defp tariff_rows(tariffs, since) do
    targets =
      for {key, _tariff} <- tariffs, {:ok, target} <- [RouteInspector.from_key(key)], do: target

    traffic = RouteInspector.traffic(targets, since)

    for {key, tariff} <- tariffs do
      %{key: key, tariff: tariff, traffic: Map.get(traffic, key, RouteInspector.no_traffic())}
    end
  end

  # ADR-0124: once one candidate in a profile has a tariff, dispatch captures
  # tariffs for every candidate, and a cloud model without one settles
  # unpriced. Shown, not changed.
  defp missing_tariffs(tariffs) do
    for profile <- RouteInspector.profiles(),
        Enum.any?(profile.targets, &Map.has_key?(tariffs, Tariffs.key(&1))),
        target <- profile.targets,
        not Map.has_key?(tariffs, Tariffs.key(target)),
        Tariffs.fetch(target) == {:error, :tariff_missing},
        do: %{target: target, profile: profile.name}
  end

  defp overrides do
    now = DateTime.utc_now()

    rows =
      Repo.all(
        from p in PriceRow,
          where: p.provenance in ["override", "negotiated"],
          order_by: [desc: p.effective_from],
          limit: 200
      )

    Enum.split_with(
      rows,
      &(is_nil(&1.effective_to) or DateTime.compare(&1.effective_to, now) == :gt)
    )
  end

  defp with_used([], _since), do: []

  # How many requests each row priced in the window: the ids each request
  # recorded in `cost_row_ids` at settlement.
  defp with_used(rows, since) do
    ids = Enum.map(rows, &Ecto.UUID.dump!(&1.id))

    %{rows: counts} =
      Repo.query!(
        """
        SELECT u.id, count(*) FROM gateway_requests r, unnest(r.cost_row_ids) AS u(id)
        WHERE r.requested_at >= $1 AND r.cost_row_ids && $2::uuid[] AND u.id = ANY($2::uuid[])
        GROUP BY u.id
        """,
        [since, ids]
      )

    used = Map.new(counts, fn [id, count] -> {Ecto.UUID.cast!(id), count} end)
    Enum.map(rows, &Map.put(&1, :used, Map.get(used, &1.id, 0)))
  end

  # ── Staging ─────────────────────────────────────────────────────────────

  @doc "An override row from the add row's params, or why it is not one yet."
  @spec override_row(params :: map()) :: {:ok, map()} | {:error, String.t()}
  def override_row(params) do
    row = %{
      pattern: String.trim(params["pattern"] || ""),
      usage_type: params["usage_type"],
      usd_per_million: String.trim(params["usd_per_million"] || ""),
      provenance: params["provenance"] || "override",
      source_ref: blank(params["source_ref"]),
      backend_id: blank(params["backend_id"]),
      effective_from: DateTime.utc_now(:second)
    }

    changeset = PriceRow.changeset(%PriceRow{}, row)

    cond do
      row.pattern == "" -> {:error, "Name the model or a prefix ending in *."}
      row.provenance not in ~w(override negotiated) -> {:error, "Choose override or negotiated."}
      not changeset.valid? -> {:error, Save.errors(changeset)}
      true -> {:ok, Map.delete(row, :effective_from)}
    end
  end

  @doc """
  What a draft override would do: the routes it would win for, the rate it
  would close, and a meter those routes use that has no rate.
  """
  @spec override_preview(row :: map()) :: map()
  def override_preview(row) do
    now = DateTime.utc_now()

    routes =
      for target <- RouteInspector.routes(),
          matches?(row.pattern, target.model),
          is_nil(row.backend_id) or row.backend_id == target.backend,
          do: target

    wins =
      Enum.filter(routes, fn target ->
        case Table.provider_candidates(target.model, row.usage_type, now, target.backend) do
          [] -> true
          [best | _] -> sort_key(row, target) < sort_key(best, target)
        end
      end)

    other = if row.usage_type == "input", do: "output", else: "input"

    missing? =
      Enum.any?(wins, fn target ->
        Table.provider_rate(target.model, other, now, target.backend) == :unpriced
      end)

    %{
      wins: wins,
      replaces: replaces(row),
      missing: missing? && PricingChange.meter(other) |> String.downcase()
    }
  end

  defp matches?(pattern, model) do
    if String.ends_with?(pattern, "*"),
      do: String.starts_with?(model, String.trim_trailing(pattern, "*")),
      else: pattern == model
  end

  @rank %{"negotiated" => 0, "override" => 1, "amortized" => 2, "catalog" => 3}

  # `Ixway.Pricing.Table`'s order; a new row is the newest at its rank.
  defp sort_key(row, target) do
    {
      if(row.backend_id == target.backend, do: 0, else: 1),
      if(String.ends_with?(row.pattern, "*"), do: 1, else: 0),
      Map.get(@rank, row.provenance, 9),
      -DateTime.to_unix(Map.get(row, :effective_from) || DateTime.utc_now(), :microsecond)
    }
  end

  defp replaces(row), do: Overrides.replaces(row)

  @doc "A feed's source document from the typed form, or why it is not one."
  @spec feed_source(params :: map()) :: {:ok, String.t(), map()} | {:error, String.t()}
  def feed_source(params) do
    id = String.trim(params["id"] || "")

    models =
      for {_index, row} <- Enum.sort(params["models"] || %{}),
          local = String.trim(row["local"] || ""),
          remote = String.trim(row["remote"] || ""),
          local != "" and remote != "",
          into: %{},
          do: {local, remote}

    with :ok <- present(id, "Name the feed."),
         :ok <- present(params["url"], "Give the feed's HTTPS address."),
         {:ok, freshness} <- freshness(params) do
      source =
        %{
          "adapter" => params["adapter"],
          "url" => String.trim(params["url"]),
          "backend" => params["backend"],
          "models" => models,
          "freshness_seconds" => freshness
        }
        |> then(
          &if(blank(params["token_env"]),
            do: Map.put(&1, "token_env", String.trim(params["token_env"])),
            else: &1
          )
        )

      {:ok, id, source}
    end
  end

  defp present(value, message), do: if(blank(value), do: :ok, else: {:error, message})

  defp freshness(%{"freshness" => amount, "freshness_unit" => unit}) do
    factor = if unit == "hours", do: 3600, else: 60

    case Integer.parse(String.trim(amount || "")) do
      {n, ""} when n * factor >= 300 and n * factor <= 86_400 -> {:ok, n * factor}
      _ -> {:error, "Rates stay good for 5 minutes to 24 hours."}
    end
  end

  defp freshness(_params), do: {:error, "Rates stay good for 5 minutes to 24 hours."}

  @doc "The typed form's params for a stored feed, or a blank one."
  @spec feed_params(id :: String.t() | nil, source :: map() | nil) :: map()
  def feed_params(nil, nil), do: blank_feed()

  def feed_params(id, source) do
    seconds = source["freshness_seconds"] || 3600

    {amount, unit} =
      if rem(seconds, 3600) == 0,
        do: {div(seconds, 3600), "hours"},
        else: {div(seconds, 60), "minutes"}

    %{
      "id" => id,
      "adapter" => source["adapter"],
      "url" => source["url"],
      "backend" => source["backend"],
      "freshness" => Integer.to_string(amount),
      "freshness_unit" => unit,
      "token_env" => source["token_env"] || "",
      "models" =>
        source["models"]
        |> Enum.sort()
        |> Enum.with_index()
        |> Map.new(fn {{local, remote}, index} ->
          {Integer.to_string(index), %{"local" => local, "remote" => remote}}
        end)
    }
  end

  defp blank_feed,
    do: %{
      "id" => "",
      "adapter" => "openrouter",
      "url" => "",
      "backend" => "",
      "freshness" => "1",
      "freshness_unit" => "hours",
      "token_env" => "",
      "models" => %{}
    }

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)

  # ── The page ────────────────────────────────────────────────────────────

  attr :prices, :map, required: true
  attr :forms, :map, required: true
  attr :draft, :map, required: true
  attr :can_manage, :boolean, required: true

  @doc "The Prices tab."
  @spec page(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page(assigns) do
    assigns =
      assign(assigns,
        staged_overrides: for({_k, %{payload: %{kind: :override}} = c} <- assigns.draft, do: c),
        staged_tariffs:
          Map.new(
            for {_k, %{payload: %{kind: :tariff}} = c} <- assigns.draft,
                do: {Tariffs.key(c.payload.target), c}
          ),
        refresh_staged: Map.has_key?(assigns.draft, PricingChange.refresh_key()),
        feeds_staged: Map.has_key?(assigns.draft, @feeds),
        feeds_key: @feeds,
        locked_reason: if(assigns.can_manage, do: nil, else: "Sign in again to make changes.")
      )

    ~H"""
    <section id="pricing-prices" class="space-y-5">
      <PricingNote.note id="prices-pricing-note" policies={@prices[:policies]} />

      <.panel id="pricing-capabilities" title="Pricing Permissions">
        <ul class="space-y-1 px-4 py-3 text-sm">
          <li>✓ Overrides and negotiated rates</li>
          <li>✓ Route prices, including judge rates</li>
          <li>✓ Price feeds</li>
          <li>✓ Preview catalogue changes; the baseline</li>
          <li :if={@prices.refresh == :enabled}>✓ Refresh provider pricing</li>
          <li :if={match?({:disabled, _}, @prices.refresh)} id="capability-refresh-refused">
            ✕ Refresh provider pricing: {elem(@prices.refresh, 1)}
          </li>
          <li :if={!@prices.gateway?}>
            ✕ Hardware cost, subscription fees:
            <.link navigate={IxwayWeb.Configure.area_path("providers")} class="link">Providers &amp; Models</.link>
          </li>
          <li :if={@prices.gateway?}>
            Hardware cost and subscription fees are in
            <.link navigate={IxwayWeb.Configure.area_path("providers")} class="link">Providers &amp; Models</.link>
          </li>
        </ul>
        <p :if={@prices.price_approvals?} class="border-t border-base-300 px-4 py-2 text-sm">
          <.link navigate={~p"/billing"} class="link">Price approvals</.link>
          <span :if={@prices.hosted}> · Review route price proposals and record approvals.</span>
          <span :if={!@prices.hosted}> · Review the financial documents this installation holds.</span>
        </p>
      </.panel>

      <.catalogue
        catalogue={@prices.catalogue}
        preview={@forms.preview}
        refresh={@prices.refresh}
        staged={@refresh_staged}
        locked_reason={@locked_reason}
      />

      <.feeds
        :if={Ixway.ManagedPolicy.visible?(@feeds_key)}
        feeds={@prices.feeds}
        form={@forms.feed}
        open={@forms.feed_open}
        editing={@forms.feed_editing}
        error={@forms.feed_error}
        backends={@prices.backends}
        staged={@feeds_staged}
        host_owned={Ixway.ManagedPolicy.setting_locked?(@feeds_key)}
        locked_reason={feeds_locked_reason(@feeds_key, @locked_reason)}
      />

      <.tariffs
        prices={@prices}
        forms={@forms}
        staged={@staged_tariffs}
        locked_reason={@locked_reason}
      />

      <.overrides
        overrides={@prices.overrides}
        closed={@prices.closed}
        staged={@staged_overrides}
        form={@forms.override}
        open={@forms.override_open}
        editing={@forms.override_editing}
        preview={@forms.override_preview}
        backends={@prices.backends}
        local_policy={(@prices[:policies] || PricingNote.policies()).local}
        locked_reason={@locked_reason}
      />
    </section>
    """
  end

  attr :catalogue, :map, required: true
  attr :preview, :any, required: true
  attr :refresh, :any, required: true
  attr :staged, :boolean, required: true
  attr :locked_reason, :string, default: nil

  defp catalogue(assigns) do
    ~H"""
    <.panel id="provider-catalogue" title="Provider Catalogue" subtitle="llm_db">
      <p class="px-4 pt-3 text-sm text-muted">
        <span :if={@catalogue.updates}>Hosted connections check LLMDB hourly for new models and prices.</span>
        <span :if={!@catalogue.updates}>External catalogue updates are disabled.</span>
        <span :if={@catalogue.automatic}>Published standard rates update automatically for the models your hosted providers serve.</span>
        <span :if={!@catalogue.automatic}>Price changes follow this installation’s approval policy.</span>
        <span :if={@catalogue.published}>Active snapshot dated {@catalogue.published}.</span>
        <.link
          href={Ixway.Docs.url("pricing#refreshing-provider-pricing")}
          target="_blank"
          class="link"
        >Refreshing provider pricing</.link>
      </p>
      <div class="ix-stats p-4">
        <%!-- drill: none — catalogue totals; rates open in the Route inspector --%>
        <.stat
          label="Rates in force"
          hint={"#{delimit(@catalogue.rates.models)} models · #{delimit(@catalogue.rates.providers)} providers"}
        >
          {delimit(@catalogue.rates.rates)}
        </.stat>
        <.stat label="Last refresh" hint={refreshed_by(@catalogue.last)}>
          {if @catalogue.last, do: PricingChange.since(@catalogue.last.finished_at), else: "—"}
        </.stat>
        <.stat label="Result" hint={not_loaded(@catalogue.last)}>
          {result(@catalogue.last && @catalogue.last.result)}
        </.stat>
      </div>
      <div class="flex flex-wrap items-center gap-2 border-t border-base-300 px-4 py-3">
        <button
          id="catalogue-preview"
          type="button"
          class="btn btn-outline btn-sm"
          phx-click="preview_pricing"
        >
          Preview changes
        </button>
        <button
          id="catalogue-refresh"
          type="button"
          class="btn btn-sm"
          phx-click="stage_refresh"
          disabled={@refresh != :enabled or @staged or not is_nil(@locked_reason)}
        >
          {if @staged, do: "Refresh staged", else: "Refresh provider pricing"}
        </button>
        <span
          :if={match?({:disabled, _}, @refresh)}
          id="catalogue-refresh-reason"
          class="text-xs text-muted"
        >
          {elem(@refresh, 1)}
        </span>
        <span :if={@refresh == :enabled && @locked_reason} class="text-xs text-muted">
          {@locked_reason}
        </span>
      </div>
      <details
        :if={skipped(@catalogue.last) != []}
        id="catalogue-skipped"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <summary class="cursor-pointer">
          Skipped models · {length(skipped(@catalogue.last))}
        </summary>
        <ul class="mt-2 space-y-1 text-xs">
          <li :for={item <- skipped(@catalogue.last)}>
            <span class="font-mono">{item["backend"] || "any provider"} / {item["model"]}</span>: {CatalogRates.explain(
              to_string(item["reason"])
            )}
          </li>
        </ul>
      </details>
      <details
        :if={loaded(@catalogue.last) != []}
        id="catalogue-loaded"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <summary class="cursor-pointer">
          Loaded models · {length(loaded(@catalogue.last))}
        </summary>
        <ul class="mt-2 space-y-1 text-xs">
          <li :for={item <- loaded(@catalogue.last)}>
            <span class="font-mono">{field(item, :backend) || "any provider"} / {field(item, :model)}</span>: {loaded_line(
              item
            )}
          </li>
        </ul>
      </details>
      <p
        :if={@preview}
        id="catalogue-preview-result"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <%= case @preview do %>
          <% {:ok, facts} -> %>
            Would add {delimit(facts.inserted)}, close {delimit(facts.closed)} and keep {delimit(
              facts.unchanged
            )}; {delimit(length(facts.skipped))} not loaded. Nothing was written.
          <% {:error, _reason} -> %>
            The preview could not be computed. Nothing was written.
        <% end %>
      </p>
      <details
        :if={match?({:ok, %{skipped: [_ | _]}}, @preview)}
        id="catalogue-preview-skipped"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <summary class="cursor-pointer">Preview: skipped models</summary>
        <ul class="mt-2 space-y-1 text-xs">
          <li :for={item <- elem(@preview, 1).skipped}>
            <span class="font-mono">{item.backend || "any provider"} / {item.model}</span>: {CatalogRates.explain(
              item.reason
            )}
          </li>
        </ul>
      </details>
      <details
        :if={match?({:ok, %{loaded_with: [_ | _]}}, @preview)}
        id="catalogue-preview-loaded"
        class="border-t border-base-300 px-4 py-2 text-sm"
      >
        <summary class="cursor-pointer">Preview: loaded models</summary>
        <ul class="mt-2 space-y-1 text-xs">
          <li :for={item <- elem(@preview, 1).loaded_with}>
            <span class="font-mono">{item.backend || "any provider"} / {item.model}</span>: {loaded_line(
              item
            )}
          </li>
        </ul>
      </details>
    </.panel>
    """
  end

  # Price feeds fetch outside URLs, so a managed install keeps them with the
  # host (ADR-0252 decision 4). The setting row's lock says the same.
  defp feeds_locked_reason(key, reason) do
    if Ixway.ManagedPolicy.setting_locked?(key), do: "Managed by your host", else: reason
  end

  attr :feeds, :list, required: true
  attr :form, :map, required: true
  attr :open, :boolean, required: true
  attr :editing, :any, required: true
  attr :error, :any, required: true
  attr :backends, :list, required: true
  attr :staged, :boolean, required: true
  attr :host_owned, :boolean, default: false
  attr :locked_reason, :string, default: nil

  defp feeds(assigns) do
    assigns =
      assign(assigns,
        model_rows:
          (assigns.form["models"] || %{})
          |> Enum.sort_by(fn {index, _} -> String.to_integer(index) end)
          |> Enum.map(&elem(&1, 1))
          |> Kernel.++([%{"local" => "", "remote" => ""}])
          |> Enum.with_index(),
        adapters: @adapters
      )

    ~H"""
    <.panel
      id="setting-routing-tariff_sources"
      title="Price Feeds"
      subtitle="time-limited rates over HTTPS"
    >
      <:actions>
        <Controls.add_button
          id="feed-add"
          label="Add feed"
          click="pricing_add"
          values={%{form: "feed"}}
          disabled={not is_nil(@locked_reason)}
        />
      </:actions>
      <p class="px-4 pt-3 text-sm text-muted">
        Fetched every five minutes. A failed fetch keeps the last rates until they run out.
        <.link href={Ixway.Docs.url("pricing#price-feeds")} target="_blank" class="link">Price feeds</.link>
      </p>
      <p :if={@host_owned} class="px-4 pt-2 text-xs">
        <span class="ix-tag">managed by your host</span>
      </p>
      <p :if={@staged} class="px-4 pt-2 text-xs">
        <span class="ix-tag is-changed">changed</span> Feed changes are staged in the review.
      </p>
      <div :if={@feeds != []} class="ix-scroll-x overflow-x-auto">
        <%!-- sort: none — a handful of feeds, by name --%>
        <table id="price-feeds" class="table table-sm">
          <thead>
            <tr>
              <th>Feed</th><th>Format</th><th>Provider</th><th>Status</th><th>
                <span class="sr-only">Actions</span>
              </th>
            </tr>
          </thead>
          <tbody>
            <tr :for={feed <- @feeds} id={"feed-" <> feed.id}>
              <td class="font-mono text-xs">
                <a
                  id={"feed-open-" <> feed.id}
                  href="#"
                  data-row-link
                  phx-click="edit_feed"
                  phx-value-id={feed.id}
                  class="link link-hover"
                >{feed.id}</a>
              </td>
              <td>{adapter_label(feed.source["adapter"])}</td>
              <td class="text-xs">
                {ProviderName.text(feed.source["backend"])} · {map_size(feed.source["models"] || %{})}
              </td>
              <td class="text-xs">
                <span :if={feed.fetched_at}>✓ fetched {TimeText.display(feed.fetched_at, :minute)}</span>
                <span :if={feed.good_until}> · good until {TimeText.display(feed.good_until, :minute)}</span>
                <span :if={!feed.fetched_at}>— not fetched yet</span>
              </td>
              <td class="text-right">
                <Controls.row_menu id={"feed-#{feed.id}-menu"} label={"Actions for feed #{feed.id}"}>
                  <:item
                    id={"feed-edit-" <> feed.id}
                    label="Edit"
                    icon="hero-pencil-square"
                    click="edit_feed"
                    values={%{id: feed.id}}
                  />
                  <:item
                    id={"feed-remove-" <> feed.id}
                    label="Remove feed"
                    icon="hero-trash"
                    click="unstage_feed"
                    values={%{id: feed.id}}
                    disabled={not is_nil(@locked_reason)}
                    danger
                  />
                </Controls.row_menu>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@feeds == []} id="price-feeds-empty" class="px-4 py-2 text-sm text-muted">
        No price feeds.
      </p>
      <p :if={@error && !@open} id="feed-error" role="alert" class="px-4 py-2 text-sm text-error">
        {@error}
      </p>

      <IxwayWeb.DashboardComponents.editor_surface
        :if={@open}
        id="feed-dialog"
        title={if @editing, do: "Edit " <> @editing, else: "Add a Feed"}
        cancel={JS.push("pricing_cancel", value: %{form: "feed"})}
      >
        <.form
          for={%{}}
          as={:feed}
          id="feed-form"
          phx-change="draft_feed"
          phx-submit="stage_feed"
          class="grid gap-3 sm:grid-cols-2"
        >
          <label class="ix-field" for="feed-id">
            <span class="label">Name</span>
            <input
              id="feed-id"
              name="feed[id]"
              value={@form["id"]}
              readonly={not is_nil(@editing)}
              class="input input-sm w-full font-mono"
              disabled={not is_nil(@locked_reason)}
            />
          </label>
          <div class="ix-field">
            <span class="label">Format</span>
            <Controls.segmented
              id="feed-adapter"
              name="feed[adapter]"
              value={@form["adapter"]}
              options={@adapters}
              aria-label="Format"
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <div class="ix-field">
            <Controls.field_picker
              id="feed-backend"
              name="feed[backend]"
              value={@form["backend"]}
              label="Provider"
              options={Enum.map(@backends, &{ProviderName.text(&1), &1})}
              prompt="Choose a provider"
              disabled={not is_nil(@locked_reason)}
            />
          </div>
          <label class="ix-field" for="feed-url">
            <span class="label">URL</span>
            <input
              id="feed-url"
              name="feed[url]"
              value={@form["url"]}
              placeholder="https://"
              class="input input-sm w-full font-mono"
              disabled={not is_nil(@locked_reason)}
            />
          </label>
          <fieldset class="sm:col-span-2 space-y-2">
            <legend class="label">Models</legend>
            <div :for={{row, index} <- @model_rows} class="flex flex-wrap items-center gap-2 text-sm">
              <input
                name={"feed[models][#{index}][local]"}
                value={row["local"]}
                placeholder="model"
                aria-label="Model"
                class="input input-sm font-mono"
                disabled={not is_nil(@locked_reason)}
              />
              <span>is called</span>
              <input
                name={"feed[models][#{index}][remote]"}
                value={row["remote"]}
                placeholder="name in the feed"
                aria-label="Name in the feed"
                class="input input-sm font-mono"
                disabled={not is_nil(@locked_reason)}
              />
              <span>in the feed</span>
            </div>
          </fieldset>
          <div class="ix-field">
            <span class="label">Rates stay good for</span>
            <div class="flex items-center gap-2">
              <input
                id="feed-freshness"
                name="feed[freshness]"
                value={@form["freshness"]}
                inputmode="numeric"
                class="input input-sm w-20"
                disabled={not is_nil(@locked_reason)}
              />
              <Controls.segmented
                id="feed-freshness-unit"
                name="feed[freshness_unit]"
                value={@form["freshness_unit"]}
                options={[{"minutes", "minutes"}, {"hours", "hours"}]}
                aria-label="Unit"
                disabled={not is_nil(@locked_reason)}
              />
            </div>
            <span class="text-xs text-muted">After a failed fetch, at most this long. 5 minutes to 24 hours.</span>
          </div>
          <label class="ix-field" for="feed-token-env">
            <span class="label">Token, from environment variable</span>
            <input
              id="feed-token-env"
              name="feed[token_env]"
              value={@form["token_env"]}
              placeholder="OPENROUTER_TOKEN"
              class="input input-sm w-full font-mono"
              disabled={not is_nil(@locked_reason)}
            />
            <span class="text-xs text-muted">Read on each node, never stored or sent to the vault.</span>
          </label>
          <p :if={@error} id="feed-error" role="alert" class="text-sm text-error sm:col-span-2">
            {@error}
          </p>
          <div class="sm:col-span-2">
            <button id="feed-stage" class="btn btn-sm" disabled={not is_nil(@locked_reason)}>Stage feed</button>
          </div>
        </.form>
      </IxwayWeb.DashboardComponents.editor_surface>
    </.panel>
    """
  end

  defp adapter_label(adapter),
    do: Enum.find_value(@adapters, adapter, fn {label, value} -> value == adapter && label end)

  defp refreshed_by(nil), do: "never refreshed"

  defp refreshed_by(%{params: %{"source" => "automatic_catalogue"}}),
    do: "automatic catalogue refresh"

  defp refreshed_by(%{requested_by: %{email: email}}), do: email
  defp refreshed_by(_operation), do: "by the deployment"

  defp result(nil), do: "—"

  defp result(result),
    do:
      "+#{result["inserted"] || 0} · closed #{result["closed"] || 0} · same #{result["unchanged"] || 0}"

  defp skipped(%{result: %{"skipped" => items}}) when is_list(items), do: items
  defp skipped(_operation), do: []

  defp loaded(%{result: %{"loaded_with" => items}}) when is_list(items), do: items
  defp loaded(_operation), do: []

  # A preview's entries carry atom keys; a stored operation result's, strings.
  defp field(item, key), do: Map.get(item, key) || Map.get(item, Atom.to_string(key))

  # What a loaded model's catalogue rows leave out (ADR-0277): fees nothing
  # meters, and billed modes whose requests settle unpriced.
  defp loaded_line(item) do
    parts =
      Enum.map(List.wrap(field(item, :fees_metered)), &(fee_label(&1) <> " metered")) ++
        listed("not metered: ", field(item, :fees_unmetered), &fee_label/1) ++
        listed("not priced: ", field(item, :conditions), &CatalogRates.set_aside_label/1)

    if parts == [], do: "token rates only", else: Enum.join(parts, "; ")
  end

  defp listed(_prefix, empty, _label) when empty in [nil, []], do: []
  defp listed(prefix, items, label), do: [prefix <> Enum.map_join(items, ", ", label)]

  defp fee_label(fee), do: CatalogRates.set_aside_label({:fee, fee})

  defp not_loaded(nil), do: nil

  defp not_loaded(%{result: result}),
    do: "↷ #{(result || %{})["skipped_count"] || 0} not loaded"

  @doc "Runs the catalogue preview: a dry run, which needs no write authority."
  @spec preview() :: {:ok, map()} | {:error, term()}
  def preview, do: Seeder.run(dry_run: true)
end
