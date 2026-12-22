defmodule IxwayWeb.Configure.PricingArea do
  @moduledoc """
  Settings › Model Pricing: two tabs. The Route inspector it once had is
  Gateway › Routing › Activity (`IxwayWeb.RoutingLive`); its old address
  opens there.

  * **Prices** (`IxwayWeb.Configure.PricingPrices`): the provider catalogue,
    price feeds, route tariffs and overrides.
  * **Baseline** (`IxwayWeb.Configure.PricingBaseline`): the savings
    baseline's typed editor.

  The old Overrides, Tariffs and Feeds tab addresses open Prices
  (`IxwayWeb.Configure`'s `retired_tabs`). Every change on these pages
  stages into the page's review and saves only from it
  (`IxwayWeb.Configure.Review`, `IxwayWeb.Configure.PricingChange`), so no
  event here writes anything: `draft_events/0` lists them all, and the frame
  admits them to anyone who may open the page, as it admits staging a
  setting. Save re-checks the viewer's authority for each change.
  """

  use IxwayWeb, :html

  import Ecto.Query
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Ixway.Economics.{Catalog, Tariffs}
  alias Ixway.Operator.{BaselineDeclaration, RouteTariffs, Settings}
  alias Ixway.Pricing.PriceRow
  alias Ixway.Repo

  alias IxwayWeb.Configure.{
    PricingBaseline,
    PricingChange,
    PricingPrices,
    Review,
    SettingRow
  }

  @behaviour IxwayWeb.Configure.Area

  @feeds "routing.tariff_sources"

  @events ~w(preview_pricing stage_refresh draft_override stage_override draft_feed
             stage_feed unstage_feed edit_feed tariff_change tariff_edit tariff_mode tariff_import
             pricing_add pricing_cancel override_edit stage_tariff delete_tariff stage_baseline)

  @impl true
  def tab(%{tab: "prices", pricing: %{prices: prices}} = assigns) do
    assigns =
      assign(assigns,
        prices: prices,
        forms: assigns.pricing_ui.forms,
        page_draft: assigns.draft
      )

    ~H"""
    <section
      :if={assigns[:page_rows] not in [nil, []]}
      id="pricing-undeclared"
      class="mb-6 space-y-2"
    >
      <h2 class="text-base font-semibold">Requests Without a Declared Price</h2>
      <p class="text-sm text-muted">
        Declared rates always win. A change applies to requests settled from now on.
      </p>
      <SettingRow.page area={@area} tab={@tab} groups={@page_rows} scope={@current_scope} />
    </section>
    <PricingPrices.page
      prices={@prices}
      forms={@forms}
      draft={@page_draft}
      can_manage={@can_manage_configuration}
    />
    """
  end

  def tab(%{tab: "baseline", pricing: %{baseline: baseline}} = assigns) do
    assigns =
      assign(assigns,
        baseline: baseline,
        page_draft: assigns.draft,
        baseline_error: assigns.pricing_ui.baseline_error
      )

    ~H"""
    <PricingBaseline.page
      baseline={@baseline}
      draft={@page_draft}
      error={@baseline_error}
      can_manage={@can_manage_configuration}
    />
    """
  end

  def tab(assigns) do
    ~H"""
    <p class="text-sm text-muted">Loading…</p>
    """
  end

  @impl true
  def events, do: @events

  @doc """
  The events of these pages. None writes: each reads, or stages into the
  review, whose Save re-checks authority. The frame admits them as it admits
  staging a setting.
  """
  @spec draft_events() :: [String.t()]
  def draft_events, do: @events

  @doc """
  Reads what the open Pricing tab shows. Called when the page opens or
  changes tab and after a save; a no-op on every other area.
  """
  @spec load(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load(%{assigns: %{area: "pricing", tab: tab}} = socket) do
    socket = ensure_ui(socket)
    assign(socket, :pricing, data(tab, socket.assigns.pricing_ui, socket))
  end

  def load(socket), do: socket

  defp ensure_ui(%{assigns: %{pricing_ui: _}} = socket), do: socket

  defp ensure_ui(socket),
    do:
      assign(socket, :pricing_ui, %{
        forms: PricingPrices.forms(),
        baseline_error: nil
      })

  defp data("prices", _ui, socket),
    do: %{prices: PricingPrices.load(socket.assigns.current_scope)}

  defp data("baseline", _ui, socket) do
    route = staged_route(socket)
    %{baseline: route |> PricingBaseline.load() |> Map.put(:draft_route, route)}
  end

  defp data(_tab, _ui, _socket), do: %{}

  defp staged_route(socket) do
    case Review.draft(socket.assigns)[PricingChange.baseline_key("route")] do
      %{payload: %{value: value}} -> value
      _ -> nil
    end
  end

  @doc "The override and negotiated price rows, newest first (Configure search reads them)."
  @spec overrides() :: [struct()]
  def overrides do
    Repo.all(
      from p in PriceRow,
        where: p.provenance in ["override", "negotiated"],
        order_by: [desc: p.effective_from],
        limit: 50
    )
  end

  @doc """
  Opens the tariff dialog the address asks for (`tariff=new|edit&route=…`,
  the Route inspector's links), through the same events and access check as
  the Add and Edit buttons. Any other value, or a route Prices does not
  offer, opens nothing.
  """
  @spec open_tariff(socket :: Phoenix.LiveView.Socket.t(), params :: map()) ::
          Phoenix.LiveView.Socket.t()
  def open_tariff(
        %{assigns: %{area: "pricing", tab: "prices", pricing: %{prices: prices}}} = socket,
        %{"tariff" => action, "route" => route}
      )
      when action in ~w(new edit) and is_binary(route) do
    if Phoenix.LiveView.connected?(socket) and
         Enum.any?(prices.targets, fn {_label, key} -> key == route end),
       do: tariff_events(socket, action, route),
       else: socket
  end

  def open_tariff(socket, _params), do: socket

  defp tariff_events(socket, "new", route) do
    socket
    |> checked("pricing_add", %{"form" => "tariff"})
    |> checked("tariff_change", %{"tariff" => %{"target" => route}})
  end

  defp tariff_events(socket, "edit", route),
    do: checked(socket, "tariff_edit", %{"route" => route})

  defp checked(socket, event, params) do
    {:noreply, socket} =
      IxwayWeb.AccessPolicy.event(
        IxwayWeb.SettingsLive,
        event,
        params,
        socket,
        &handle_event(event, &1, &2)
      )

    socket
  end

  # ── Events ──────────────────────────────────────────────────────────────

  @impl true
  def handle_event("preview_pricing", _params, socket),
    do: {:noreply, put_form(socket, :preview, PricingPrices.preview())}

  def handle_event("stage_refresh", _params, socket) do
    preview =
      case socket.assigns.pricing_ui.forms.preview do
        {:ok, facts} -> %{"inserted" => facts.inserted, "closed" => facts.closed}
        _ -> nil
      end

    {:noreply,
     Review.stage_object(socket, %{
       key: PricingChange.refresh_key(),
       object: PricingChange,
       payload: %{kind: :refresh, preview: preview},
       order: 1_000
     })}
  end

  # Prices' three editors (tariff, feed, override) open in a dialog only on
  # Add or Edit. Add opens a blank form; Cancel closes it and drops the draft.
  def handle_event("pricing_add", %{"form" => form}, socket)
      when form in ~w(tariff feed override),
      do: {:noreply, socket |> reset_form(form) |> put_form(open_field(form), true)}

  def handle_event("pricing_cancel", %{"form" => form}, socket)
      when form in ~w(tariff feed override),
      do: {:noreply, reset_form(socket, form)}

  # Rows are never edited in place: Edit fills the add form from the row, so
  # staging it replaces the row (the preview names what it closes).
  def handle_event("override_edit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.pricing.prices.overrides, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      row ->
        params = PricingPrices.override_params(row)

        preview =
          case PricingPrices.override_row(params) do
            {:ok, draft} -> PricingPrices.override_preview(draft)
            {:error, sentence} -> sentence
          end

        {:noreply,
         socket
         |> put_form(:override, params)
         |> put_form(:override_preview, preview)
         |> put_form(
           :override_editing,
           row.pattern <> " · " <> PricingChange.meter(row.usage_type)
         )
         |> put_form(:override_open, true)}
    end
  end

  def handle_event("draft_override", %{"price" => params}, socket) do
    preview =
      case PricingPrices.override_row(params) do
        {:ok, row} -> PricingPrices.override_preview(row)
        {:error, _} -> nil
      end

    {:noreply, socket |> put_form(:override, params) |> put_form(:override_preview, preview)}
  end

  def handle_event("stage_override", %{"price" => params}, socket) do
    case PricingPrices.override_row(params) do
      {:ok, row} ->
        preview = PricingPrices.override_preview(row)

        {:noreply,
         socket
         |> Review.stage_object(%{
           key: PricingChange.override_key(row),
           object: PricingChange,
           payload: %{
             kind: :override,
             row: row,
             replaces: preview.replaces,
             missing: preview.missing
           },
           order: 1_100
         })
         |> reset_form("override")}

      {:error, sentence} ->
        {:noreply, socket |> put_form(:override, params) |> put_form(:override_preview, sentence)}
    end
  end

  def handle_event("draft_feed", %{"feed" => params}, socket),
    do: {:noreply, socket |> put_form(:feed, filled_models(params)) |> put_form(:feed_error, nil)}

  def handle_event("edit_feed", %{"id" => id}, socket) do
    case Map.fetch(feeds(socket), id) do
      {:ok, source} ->
        {:noreply,
         socket
         |> put_form(:feed, PricingPrices.feed_params(id, source))
         |> put_form(:feed_editing, id)
         |> put_form(:feed_error, nil)
         |> put_form(:feed_open, true)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("stage_feed", %{"feed" => params}, socket) do
    editing = socket.assigns.pricing_ui.forms.feed_editing

    with {:ok, id, source} <- PricingPrices.feed_source(params),
         :ok <- new_name(feeds(socket), id, editing),
         {:ok, socket} <- stage_feeds(socket, Map.put(feeds(socket), id, source)) do
      {:noreply, reset_form(socket, "feed")}
    else
      {:error, sentence} ->
        {:noreply,
         socket |> put_form(:feed, filled_models(params)) |> put_form(:feed_error, sentence)}
    end
  end

  def handle_event("unstage_feed", %{"id" => id}, socket) do
    case stage_feeds(socket, Map.delete(feeds(socket), id)) do
      {:ok, socket} -> {:noreply, socket}
      {:error, sentence} -> {:noreply, put_form(socket, :feed_error, sentence)}
    end
  end

  def handle_event("tariff_change", %{"tariff" => params}, socket) do
    form = socket.assigns.pricing_ui.forms.tariff

    socket =
      if params["target"] == form["target"] do
        put_form(socket, :tariff, Map.merge(form, short_only(params)))
      else
        # A draft belongs to its route: never carry another model's prices
        # into the new selection.
        socket
        |> put_form(:tariff, Map.put(RouteTariffs.defaults(), "target", params["target"]))
        |> put_form(:tariff_catalog, RouteTariffs.catalog_preview(params["target"]))
        |> put_form(:tariff_editing, nil)
        |> put_form(:tariff_message, nil)
      end

    {:noreply, socket}
  end

  def handle_event("tariff_edit", %{"route" => route}, socket) do
    scope = socket.assigns.pricing.prices.financial_scope

    case scope && Tariffs.all(scope)[route] do
      nil ->
        {:noreply, socket}

      tariff ->
        form =
          case RouteTariffs.to_guided(tariff) do
            {:ok, guided} -> Map.put(guided, "target", route)
            :error -> advanced(RouteTariffs.defaults(), tariff, route)
          end

        {:noreply,
         socket
         |> put_form(:tariff, form)
         |> put_form(:tariff_editing, route)
         |> put_form(:tariff_catalog, RouteTariffs.catalog_preview(route))
         |> put_form(:tariff_message, nil)
         |> put_form(:tariff_open, true)}
    end
  end

  def handle_event("tariff_mode", %{"mode" => "advanced"}, socket) do
    form = socket.assigns.pricing_ui.forms.tariff

    case RouteTariffs.proposal(form) do
      {:ok, tariff} -> {:noreply, put_form(socket, :tariff, advanced(form, tariff))}
      _ -> {:noreply, put_form(socket, :tariff, Map.put(form, "mode", "advanced"))}
    end
  end

  def handle_event("tariff_mode", %{"mode" => "guided"}, socket) do
    form = socket.assigns.pricing_ui.forms.tariff

    with {:ok, doc} <- Jason.decode(form["advanced"] || ""),
         {:ok, guided} <- RouteTariffs.to_guided(doc) do
      {:noreply, put_form(socket, :tariff, Map.put(guided, "target", form["target"]))}
    else
      _ ->
        {:noreply,
         put_form(socket, :tariff_message, "The form cannot show every rule in this document.")}
    end
  end

  def handle_event("tariff_import", _params, socket) do
    form = socket.assigns.pricing_ui.forms.tariff

    case RouteTariffs.import_catalog(form) do
      {:ok, tariff} ->
        {:noreply,
         socket
         |> put_form(:tariff, advanced(Map.put(form, "source", tariff["source"]), tariff))
         |> put_form(
           :tariff_message,
           "Proposal loaded, not staged. Confirm the start, coverage and billing context, then stage it."
         )}

      {:error, reason} ->
        {:noreply, put_form(socket, :tariff_message, Catalog.explain(reason))}
    end
  end

  def handle_event("delete_tariff", %{"route" => route, "revision" => revision}, socket) do
    prices = socket.assigns.pricing.prices

    with false <- prices.hosted,
         {:ok, [backend, model]} <- Jason.decode(route),
         current when is_map(current) <- Tariffs.all(prices.financial_scope)[route],
         true <- current["revision"] == revision do
      target = %{backend: backend, model: model}

      socket =
        Review.stage_object(socket, %{
          key: PricingChange.tariff_key(target),
          object: PricingChange,
          payload: %{
            kind: :delete_tariff,
            target: target,
            previous: revision,
            before: RouteTariffs.summary(current)
          },
          order: 1_200
        })

      Review.handle_event("open_review", %{}, socket)
    else
      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "This route price cannot be deleted. Reload local prices and try again."
         )}
    end
  end

  def handle_event("stage_tariff", params, socket) do
    form =
      Map.merge(socket.assigns.pricing_ui.forms.tariff, short_only(params["tariff"] || %{}))

    prices = socket.assigns.pricing.prices

    with {:ok, target} <- RouteTariffs.target(form["target"]),
         {:ok, tariff} <- RouteTariffs.proposal(form) do
      current =
        prices.financial_scope && Tariffs.all(prices.financial_scope)[Tariffs.key(target)]

      {:noreply,
       socket
       |> Review.stage_object(%{
         key: PricingChange.tariff_key(target),
         object: PricingChange,
         payload: %{
           kind: :tariff,
           target: target,
           tariff: Map.delete(tariff, "revision"),
           previous: current && current["revision"],
           before: current && RouteTariffs.summary(current),
           hosted: prices.hosted,
           financial_scope: prices.financial_scope
         },
         order: 1_200
       })
       |> reset_form("tariff")
       |> put_form(:tariff_message, "Staged. Review and save it with the bar below.")}
    else
      {:error, :unknown_target} ->
        {:noreply, put_form(socket, :tariff_message, "Choose the route this price is for.")}

      {:error, _reason} ->
        message =
          if form["coverage"] in [nil, ""],
            do: "Choose what the rates cover.",
            else: "Check the source, start date and rates."

        {:noreply, put_form(socket, :tariff_message, message)}
    end
  end

  def handle_event("stage_baseline", %{"baseline" => params}, socket) do
    data = socket.assigns.pricing.baseline

    case PricingBaseline.changes(params, data.current) do
      {:ok, changes} ->
        changed = Map.new(changes)

        socket =
          BaselineDeclaration.fields()
          |> Enum.with_index()
          |> Enum.reduce(socket, &stage_baseline_field(&1, &2, changed, data))

        {:noreply, socket |> put_ui([:baseline_error], nil) |> what_if(data, changed["route"])}

      {:error, sentence} ->
        {:noreply, put_ui(socket, [:baseline_error], sentence)}
    end
  end

  def handle_event(_event, _params, socket),
    do: {:noreply, put_flash(socket, :error, "That page is no longer open.")}

  defp stage_baseline_field({field, index}, socket, changed, data) do
    key = PricingChange.baseline_key(field)

    if Map.has_key?(changed, field),
      do:
        Review.stage_object(socket, %{
          key: key,
          object: PricingChange,
          payload: %{
            kind: :baseline,
            field: field,
            value: changed[field],
            before: data.current[field],
            consequences: PricingBaseline.consequences(field, data, data.source)
          },
          order: 1_300 + index
        }),
      else: Review.unstage(socket, key)
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp put_ui(socket, path, value),
    do: assign(socket, :pricing_ui, put_in(socket.assigns.pricing_ui, path, value))

  defp put_form(socket, field, value), do: put_ui(socket, [:forms, field], value)

  # A form back to how the page opens it: blank and closed.
  defp reset_form(socket, form) do
    blank = PricingPrices.forms()

    Enum.reduce(form_fields(form), socket, &put_form(&2, &1, Map.fetch!(blank, &1)))
  end

  defp form_fields("tariff"),
    do: ~w(tariff tariff_catalog tariff_editing tariff_message tariff_open)a

  defp form_fields("feed"), do: ~w(feed feed_editing feed_error feed_open)a

  defp form_fields("override"),
    do: ~w(override override_preview override_editing override_open)a

  defp open_field("tariff"), do: :tariff_open
  defp open_field("feed"), do: :feed_open
  defp open_field("override"), do: :override_open

  # The feeds document as the review has it: staged, else stored.
  defp feeds(socket),
    do: Review.staged(Review.draft(socket.assigns), @feeds, Settings.value!(@feeds))

  defp stage_feeds(socket, document),
    do:
      Review.stage_value(
        socket,
        @feeds,
        document,
        socket.assigns.pricing.prices.feeds_revision
      )

  defp new_name(feeds, id, editing) do
    if Map.has_key?(feeds, id) and id != editing,
      do: {:error, "A feed named #{id} exists. Edit it instead."},
      else: :ok
  end

  # The form always renders one blank model row to type into, and posts it
  # back on every change; kept, each change would add another.
  defp filled_models(%{"models" => models} = params) when is_map(models),
    do:
      Map.put(
        params,
        "models",
        Map.reject(models, fn {_index, row} ->
          String.trim(row["local"] || "") == "" and String.trim(row["remote"] || "") == ""
        end)
      )

  defp filled_models(params), do: params

  # The guided form posts every field; with long requests off, its long rates
  # and threshold are not part of the tariff.
  defp short_only(%{"long" => "false"} = params),
    do:
      Map.merge(params, Map.new(~w(threshold long_input long_output long_cache_read), &{&1, ""}))

  defp short_only(params), do: params

  defp advanced(form, tariff, route \\ nil) do
    form
    |> Map.put("advanced", Jason.encode!(Map.delete(tariff, "revision"), pretty: true))
    |> Map.put("mode", "advanced")
    |> then(&if(route, do: Map.put(&1, "target", route), else: &1))
  end

  # The what-if re-prices a week of usage, so it runs again only when the
  # staged baseline model changes.
  defp what_if(socket, data, route) do
    if route == Map.get(data, :draft_route),
      do: socket,
      else:
        assign(socket, :pricing, %{
          baseline:
            data
            |> Map.put(:what_if, PricingBaseline.what_if(data.current["route"], route))
            |> Map.put(:draft_route, route)
        })
  end
end
