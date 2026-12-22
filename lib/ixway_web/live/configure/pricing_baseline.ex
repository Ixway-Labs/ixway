defmodule IxwayWeb.Configure.PricingBaseline do
  @moduledoc """
  Settings › Model Pricing › Baseline: the typed editor for the savings
  baseline. It chooses what savings are priced against
  (each request's own model by default, or one declared model; ADR-0270),
  names a provider as well as a model, takes effect when saved, records caps
  without enforcing them, and shows last week's usage re-priced at the draft
  beside the declaration in force.

  Each field stages as its own change in the page's review
  (`IxwayWeb.Configure.PricingChange`, `:baseline`) and is written by
  `Ixway.Operator.BaselineDeclaration` under the pricing capability.
  """

  use IxwayWeb, :html

  import Ecto.Query

  alias Ixway.Gateway.Registry
  alias Ixway.ManagedPolicy
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{BaselineDeclaration, GatewayConfig, SettingChange}
  alias Ixway.Pricing.{BaselineWhatIf, RouteInspector, Table}
  alias Ixway.Repo
  alias IxwayWeb.Configure.PricingChange
  alias IxwayWeb.{Filters, ProviderName, TimeText}

  @meters ~w(input output cache_read cache_write_5m cache_write_1h)
  @week 7 * 86_400
  @month 30 * 86_400

  @doc "What the page reads; `draft` is the staged route, if one is staged."
  @spec load(draft_route :: map() | nil) :: map()
  def load(draft_route) do
    current = BaselineDeclaration.current()
    in_force = Registry.baseline()

    %{
      current: current,
      in_force: in_force,
      source: GatewayConfig.current_with_metadata().source,
      # The baseline field's owner, not the whole topology's.
      managed:
        ManagedPolicy.managed?() and
          ManagedPolicy.Gateway.topology_field_owner("baseline") == :deployment,
      options: options(current["route"]),
      priced: priced_30d(),
      changed: last_change(),
      what_if: what_if(current["route"], draft_route)
    }
  end

  @doc "Re-prices last week's recorded usage at the baseline in force and at the draft."
  @spec what_if(in_force :: map() | nil, draft :: map() | nil) :: map()
  def what_if(in_force, draft) do
    since = DateTime.add(DateTime.utc_now(), -@week)

    {[now, staged], truncated?} =
      BaselineWhatIf.compare([baseline(in_force), baseline(draft || in_force)], since)

    %{in_force: now, draft: staged, truncated: truncated?}
  end

  defp baseline(nil), do: nil
  defp baseline(%{"model" => model} = route), do: %{model: model, backend: route["backend"]}

  defp options(current) do
    now = DateTime.utc_now()

    routes =
      for target <- RouteInspector.routes() do
        priced =
          Enum.count(
            @meters,
            &match?({:ok, _}, Table.resolve(target.model, &1, now, target.backend))
          )

        {priced, target}
      end
      |> Enum.sort_by(fn {priced, target} -> {-priced, target.backend, target.model} end)

    listed =
      Enum.map(routes, fn {priced, target} ->
        {ProviderName.text(target.backend) <> " / " <> target.model,
         key(%{"backend" => target.backend, "model" => target.model}),
         "#{if priced == length(@meters), do: "✓", else: "↷"} #{priced} of #{length(@meters)} meters"}
      end)

    # A model-only baseline (no provider) stays choosable until changed.
    if current && current["backend"] in [nil, ""] do
      [{current["model"] <> " (any provider)", key(current), "no provider"} | listed]
    else
      listed
    end
  end

  @doc "A route's picker value."
  @spec key(route :: map() | nil) :: String.t()
  def key(nil), do: ""
  def key(route), do: Jason.encode!([route["backend"] || "", route["model"]])

  @doc "The route a picker value names."
  @spec route(key :: String.t()) :: map() | nil
  def route(key) do
    case Jason.decode(key || "") do
      {:ok, [backend, model]} when is_binary(model) and model != "" ->
        %{"backend" => if(backend == "", do: nil, else: backend), "model" => model}

      _ ->
        nil
    end
  end

  defp priced_30d do
    since = DateTime.add(DateTime.utc_now(), -@month)

    Repo.one(
      from r in RequestRecord,
        where: r.requested_at >= ^since and not is_nil(r.baseline_model),
        select: %{total: count(r.id), priced: filter(count(r.id), not r.baseline_unpriced)}
    )
  end

  # The newest topology change that moved the baseline, for "Changed … by".
  defp last_change do
    Repo.all(
      from c in SettingChange,
        where: c.setting_key == "gateway.topology",
        order_by: [desc: c.inserted_at],
        limit: 20,
        preload: [:changed_by]
    )
    |> Enum.find(fn change ->
      get_in(change.old_value || %{}, ["value", "baseline"]) !=
        get_in(change.new_value || %{}, ["value", "baseline"])
    end)
  end

  @doc """
  The fields a submitted form changes from the baseline in force:
  `{field, value}` for each, or `{:error, sentence}`.
  """
  @spec changes(params :: map(), current :: map()) ::
          {:ok, [{String.t(), term()}]} | {:error, String.t()}
  def changes(params, current) do
    with {:ok, cap_usd} <- cap_usd(params),
         {:ok, cap_tokens} <- cap_tokens(params),
         {:ok, ends} <- ends(params) do
      submitted = %{
        "route" => route(params["route"]),
        # A disabled control posts nothing: the basis stays as it is.
        "basis" => params["basis"] || current["basis"],
        "ref" => blank(params["ref"]),
        "effective_to" => ends,
        "monthly_cap_usd" => cap_usd,
        "monthly_cap_tokens" => cap_tokens
      }

      {:ok,
       for(
         field <- BaselineDeclaration.fields(),
         submitted[field] != current[field],
         do: {field, submitted[field]}
       )}
    end
  end

  defp cap_usd(%{"monthly_cap_usd_none" => "true"}), do: {:ok, nil}

  defp cap_usd(params) do
    case String.replace(params["monthly_cap_usd"] || "", ~r/[\s$,]/u, "") do
      "" ->
        {:ok, nil}

      text ->
        dollars(Decimal.parse(text))
    end
  end

  defp dollars({amount, ""}) do
    if Decimal.gt?(amount, 0),
      do: {:ok, Decimal.to_string(amount, :normal)},
      else: {:error, "A spend cap is above $0, or No cap."}
  end

  defp dollars(_invalid), do: {:error, "Enter the spend cap in dollars, or No cap."}

  defp cap_tokens(%{"monthly_cap_tokens_none" => "true"}), do: {:ok, nil}

  defp cap_tokens(params) do
    case String.trim(params["monthly_cap_tokens"] || "") do
      "" ->
        {:ok, nil}

      text ->
        case Integer.parse(text) do
          {n, ""} when n > 0 -> {:ok, n}
          _ -> {:error, "Enter the token cap as a whole number, or No cap."}
        end
    end
  end

  defp ends(%{"ends" => "date", "effective_to" => date}) when is_binary(date) and date != "" do
    with {:ok, day} <- Date.from_iso8601(date),
         :gt <- Date.compare(day, Date.utc_today()) do
      {:ok, "#{Date.to_iso8601(day)}T00:00:00Z"}
    else
      _ -> {:error, "An end date is a day after today."}
    end
  end

  defp ends(%{"ends" => "date"}), do: {:error, "Choose the day the baseline ends."}
  defp ends(_params), do: {:ok, nil}

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  @doc "The consequence lines a staged baseline field states in the review."
  @spec consequences(field :: String.t(), baseline :: map(), source :: atom()) :: [String.t()]
  def consequences(field, data, source) do
    settled = data.priced && data.priced.total

    [
      field == "route" &&
        "Applies to requests settled after you save. The #{delimit(settled || 0)} requests already settled keep #{BaselineDeclaration.text("route", data.current["route"])}; nothing is recomputed.",
      field == "route" &&
        "Savings for any window that spans this change add up two baselines. Savings lists each request's baseline and reference.",
      field == "basis" &&
        "Applies to requests settled after you save. Requests already settled keep the basis they were priced against; nothing is recomputed.",
      field == "basis" &&
        "Savings for any window that spans this change add up two bases, and Savings names each.",
      field in ~w(monthly_cap_usd monthly_cap_tokens) &&
        "Recorded on each request; savings do not stop at it yet.",
      source == :config &&
        "This installation's topology comes from config. Saving stores it in the database, and later edits to the topology in config stop applying."
    ]
    |> Enum.reject(&(&1 in [nil, false]))
  end

  attr :baseline, :map, required: true
  attr :draft, :map, required: true
  attr :error, :any, default: nil
  attr :can_manage, :boolean, required: true

  @doc "The Baseline tab."
  @spec page(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page(assigns) do
    staged =
      for {_k, %{payload: %{kind: :baseline} = p}} <- assigns.draft,
          into: %{},
          do: {p.field, p.value}

    shown = Map.merge(assigns.baseline.current, staged)

    assigns =
      assign(assigns,
        staged: staged,
        shown: shown,
        locked: assigns.baseline.managed or not assigns.can_manage,
        no_baseline: is_nil(shown["route"]),
        requested: shown["basis"] != "declared"
      )

    ~H"""
    <section id="pricing-baseline" class="space-y-4">
      <p class="text-sm text-muted">
        A saving is what a request would have cost at its baseline, less what it cost.
        <.link
          id="baseline-docs"
          href={Ixway.Docs.url("pricing#baseline-editor")}
          target="_blank"
          class="link"
        >Editing the baseline</.link>
      </p>
      <p :if={@baseline.managed} id="baseline-managed" class="ix-reauth text-sm">
        Managed installation: the deployment sets the baseline, and it is read-only here.
      </p>

      <div class="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,22rem)]">
        <.panel id="baseline-declaration" title="Declaration" subtitle="Instance">
          <.form
            for={%{}}
            as={:baseline}
            id="baseline-form"
            phx-change="stage_baseline"
            phx-submit="stage_baseline"
            class="space-y-5 p-4"
          >
            <div class="ix-field">
              <span class="label">
                Price savings against
                <span :if={Map.has_key?(@staged, "basis")} class="ix-tag is-changed">changed</span>
              </span>
              <Controls.segmented
                id="baseline-basis"
                name="baseline[basis]"
                value={@shown["basis"]}
                options={[{"Each request's model", "requested"}, {"One declared model", "declared"}]}
                aria-label="Price savings against"
                disabled={@locked or @no_baseline}
              />
              <span :if={@requested} id="baseline-basis-help" class="text-xs text-muted">
                Recommended. Each request is priced at the model it asked for, where it would have gone.
              </span>
              <span :if={!@requested} id="baseline-basis-help" class="text-xs text-muted">
                Every request is priced against the one declared model below, whatever it asked for.
              </span>
            </div>

            <div class="ix-field">
              <span class="label">
                {if @requested, do: "Fallback model", else: "Baseline model"}
                <span :if={Map.has_key?(@staged, "route")} class="ix-tag is-changed">changed</span>
              </span>
              <span :if={@requested} id="baseline-route-help" class="text-xs text-muted">
                The fallback, for requests that named a routing profile, an alias or a model with no price.
              </span>
              <span :if={!@requested} id="baseline-route-help" class="text-xs text-muted">
                The model and provider this traffic would otherwise have gone to. Priced at that provider's rates.
              </span>
              <Controls.picker
                id="baseline-route"
                name="baseline[route]"
                value={key(@shown["route"])}
                options={@baseline.options}
                placeholder="Choose a provider and model"
                disabled={@locked}
              />
            </div>

            <label class="ix-field" for="baseline-ref">
              <span class="label">Declaration reference
              <span :if={Map.has_key?(@staged, "ref")} class="ix-tag is-changed">changed</span></span>
              <span class="text-xs text-muted">The contract or decision this baseline comes from. Recorded on every request it prices.</span>
              <input
                id="baseline-ref"
                name="baseline[ref]"
                value={@shown["ref"]}
                class="input input-sm w-full"
                disabled={@locked or @no_baseline}
              />
            </label>

            <div class="ix-field">
              <span class="label">Takes effect</span>
              <span class="text-sm">When you save. Requests already settled keep the baseline they were priced against.</span>
            </div>

            <div class="ix-field">
              <span class="label">Ends
              <span :if={Map.has_key?(@staged, "effective_to")} class="ix-tag is-changed">changed</span></span>
              <span class="text-xs text-muted">After the end, the declared model prices nothing; a request that needs it reads unknown.</span>
              <div class="flex flex-wrap items-center gap-2">
                <Controls.segmented
                  id="baseline-ends"
                  name="baseline[ends]"
                  value={if @shown["effective_to"], do: "date", else: "open"}
                  options={[{"Open-ended", "open"}, {"On a date", "date"}]}
                  aria-label="Ends"
                  disabled={@locked or @no_baseline}
                />
                <IxwayWeb.CoreComponents.calendar_input
                  :if={@shown["effective_to"]}
                  id="baseline-effective-to"
                  type="date"
                  name="baseline[effective_to]"
                  value={String.slice(@shown["effective_to"] || "", 0, 10)}
                  class="input input-sm"
                  disabled={@locked or @no_baseline}
                />
              </div>
            </div>

            <div class="ix-field">
              <span class="label">
                <label for="baseline-cap-usd">Monthly spend cap</label>
                <span :if={Map.has_key?(@staged, "monthly_cap_usd")} class="ix-tag is-changed">changed</span>
                <span class="ix-tag">recorded, not enforced</span>
              </span>
              <span class="text-xs text-muted">The most this traffic would have been allowed to cost at the baseline.</span>
              <div class="flex flex-wrap items-center gap-3">
                <Controls.money
                  id="baseline-cap-usd"
                  name="baseline[monthly_cap_usd]"
                  value={@shown["monthly_cap_usd"]}
                  period="per month"
                  disabled={@locked or @no_baseline}
                />
                <label class="ix-none" for="baseline-cap-usd-none">
                  <input
                    type="hidden"
                    name="baseline[monthly_cap_usd_none]"
                    value="false"
                    disabled={@locked or @no_baseline}
                  />
                  <input
                    type="checkbox"
                    id="baseline-cap-usd-none"
                    name="baseline[monthly_cap_usd_none]"
                    value="true"
                    checked={is_nil(@shown["monthly_cap_usd"])}
                    class="checkbox checkbox-sm"
                    disabled={@locked or @no_baseline}
                  /> No cap
                </label>
              </div>
            </div>

            <div class="ix-field">
              <span class="label">
                <label for="baseline-cap-tokens">Monthly token cap</label>
                <span :if={Map.has_key?(@staged, "monthly_cap_tokens")} class="ix-tag is-changed">changed</span>
                <span class="ix-tag">recorded, not enforced</span>
              </span>
              <Controls.number
                id="baseline-cap-tokens"
                name="baseline[monthly_cap_tokens]"
                value={@shown["monthly_cap_tokens"]}
                control={%{unit: "tokens", min: 1, step: 1, none: %{value: nil, label: "No cap"}}}
                disabled={@locked or @no_baseline}
              />
            </div>

            <p :if={@error} id="baseline-error" role="alert" class="text-sm text-error">{@error}</p>
            <p :if={@no_baseline and not @locked} class="text-xs text-muted">
              Choose a baseline model first; the other terms belong to it.
            </p>
          </.form>
        </.panel>

        <div class="space-y-4">
          <.panel id="baseline-in-force" title="Current Baseline">
            <div :if={@baseline.in_force} class="space-y-1 px-4 py-3 text-sm">
              <p class="font-mono">{BaselineDeclaration.text("route", @baseline.current["route"])}</p>
              <p id="baseline-in-force-basis" class="text-xs">
                {if @baseline.current["basis"] == "declared",
                  do: "Prices every request",
                  else: "Fallback; each request is priced against the model it asked for"}
              </p>
              <p class="text-xs text-muted">{in_force_line(@baseline.in_force)}</p>
              <p
                :if={@baseline.priced && @baseline.priced.total > 0}
                id="baseline-priced"
                class="text-xs"
              >
                Baseline priced · 30 days: {if @baseline.priced.priced == @baseline.priced.total,
                  do: "✓",
                  else: "↷"} {delimit(@baseline.priced.priced)} of {delimit(@baseline.priced.total)}
              </p>
              <p :if={@baseline.changed} class="text-xs text-muted">
                Changed {PricingChange.since(@baseline.changed.inserted_at)} by {(@baseline.changed.changed_by &&
                                                                                    @baseline.changed.changed_by.email) ||
                  "the deployment"} ·
                <.link
                  navigate={IxwayWeb.Configure.tab_path("instance", "topology") <> "#setting-gateway-topology"}
                  class="link"
                >History</.link>
              </p>
            </div>
            <p :if={!@baseline.in_force} id="baseline-none" class="px-4 py-3 text-sm">
              No model declared. Each request is priced at the model it asked for.
            </p>
          </.panel>

          <.panel id="baseline-what-if" title="Draft Impact" subtitle={Filters.preset_label(:week)}>
            <%!-- sort: none — two columns compared side by side --%>
            <%!-- drill: none — a two-column what-if with nothing to open --%>
            <table class="table table-sm">
              <thead>
                <tr>
                  <th scope="col"><span class="sr-only">Metric</span></th><th class="text-right">
                    in force
                  </th><th class="text-right">draft</th>
                </tr>
              </thead>
              <tbody>
                <tr>
                  <td>Baseline cost</td><td class="is-num text-right">
                    <.money amount={value(@baseline.what_if.in_force, :baseline_cost)} />
                  </td><td class="is-num text-right">
                    <.money amount={value(@baseline.what_if.draft, :baseline_cost)} />
                  </td>
                </tr>
                <tr>
                  <td>Saving, priced requests</td><td class="is-num text-right">
                    <.money amount={value(@baseline.what_if.in_force, :saving)} />
                  </td><td class="is-num text-right">
                    <.money amount={value(@baseline.what_if.draft, :saving)} />
                  </td>
                </tr>
                <tr>
                  <td>Requests with a saving</td><td class="is-num text-right">
                    {count(@baseline.what_if.in_force, :with_saving)}
                  </td><td class="is-num text-right">
                    {count(@baseline.what_if.draft, :with_saving)}
                  </td>
                </tr>
                <tr>
                  <td>Baseline unpriced</td><td class="is-num text-right">
                    {count(@baseline.what_if.in_force, :baseline_unpriced)}
                  </td><td class="is-num text-right">
                    {count(@baseline.what_if.draft, :baseline_unpriced)}
                  </td>
                </tr>
              </tbody>
            </table>
            <p class="px-4 py-2 text-xs text-muted">
              Last week's recorded usage, re-priced at each baseline. A what-if: it changes nothing already settled.
              <span :if={@requested}>
                Every request is re-priced at the declared model here, though it prices only fallback requests.
              </span>
              <span :if={@baseline.what_if.truncated}>Only the most recent 20,000 requests are read.</span>
            </p>
          </.panel>
        </div>
      </div>
    </section>
    """
  end

  # Iodata: the instants are localised `<time>` elements, not text.
  defp in_force_line(baseline) do
    [
      baseline.effective_from && ["Since ", TimeText.display(baseline.effective_from, :minute)],
      if(baseline.effective_to,
        do: ["until ", TimeText.display(baseline.effective_to, :minute)],
        else: "open-ended"
      ),
      baseline.ref && "reference " <> baseline.ref,
      caps(baseline)
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.intersperse(" · ")
  end

  # A cap that is declared is shown as the bound it is; one that is not reads
  # as no cap, never as an absence.
  defp caps(%{monthly_cap_usd: nil, monthly_cap_tokens: nil}), do: "no cap"

  defp caps(baseline) do
    [
      baseline.monthly_cap_usd && "cap #{IxwayWeb.Metric.money(baseline.monthly_cap_usd)} a month",
      baseline.monthly_cap_tokens && "cap #{delimit(baseline.monthly_cap_tokens)} tokens a month"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp value(nil, _field), do: nil
  defp value(result, field), do: Map.fetch!(result, field)

  defp count(nil, _field), do: "—"
  defp count(result, field), do: delimit(Map.fetch!(result, field))
end
