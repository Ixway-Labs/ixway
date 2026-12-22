defmodule IxwayWeb.DashboardComponents do
  @moduledoc """
  The dashboard's shared vocabulary, on top of daisyUI.

  `CoreComponents` owns forms and flashes; `DataTable` owns tables. The
  observation plane needs a different set, and two of these carry product
  rules rather than styling:

  `IxwayWeb.DashboardMetrics.money/1` and `IxwayWeb.DashboardMetrics.token_count/1` exist so **UNPRICED never renders as `$0`**.
  That invariant is enforced in the ledger, in pricing, and in the
  counterfactual, and it would be undone by one template writing
  `$\#{row.cost_usd}` against a nil. Making the honest rendering the *easy* one
  is how it survives contact with a hundred future templates.

  `provenance/1` renders the estimate badge. Every attributed number
  carries a method, and desaturating the estimated ones is the difference
  between a dashboard people trust and one they don't.
  """

  use Phoenix.Component
  use Gettext, backend: IxwayWeb.Gettext

  import IxwayWeb.CoreComponents, only: [icon: 1]

  alias IxwayWeb.{AccessPolicy, DashboardMetrics, DurationText, Terms}

  # Keep direct calls and captures working across the split. The standard
  # template imports point at the component definitions in DashboardMetrics
  # so Phoenix can verify their attributes and slots at compile time.
  @doc "Renders a headline tile with its optional drill link and basis."
  @spec stat(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate stat(assigns), to: DashboardMetrics

  @doc "Returns the text colour for a metric's tone."
  @spec tone_class(tone :: :positive | :warning | :danger | :neutral | :hero) :: String.t() | nil
  defdelegate tone_class(tone), to: DashboardMetrics

  @doc "Distinguishes priced, unpriced, hidden and pending amounts."
  @spec money(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate money(assigns), to: DashboardMetrics

  @doc "Names the requests omitted from a price subtotal."
  @spec unpriced_text(count :: non_neg_integer()) :: String.t()
  defdelegate unpriced_text(count), to: DashboardMetrics

  @doc "Leads with tokens when fewer than half of requests have a price."
  @spec lead_unit(
          requests :: non_neg_integer() | nil,
          coverage :: [priced: non_neg_integer() | nil] | [unpriced: non_neg_integer() | nil]
        ) :: :spend | :tokens
  defdelegate lead_unit(requests, coverage), to: DashboardMetrics

  @doc "Labels a figure as measured, estimated or mixed."
  @spec basis_marker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate basis_marker(assigns), to: DashboardMetrics

  @doc "Explains the basis of a figure in a tooltip."
  @spec basis_title(kind :: :measured | :estimated | :mixed) :: String.t()
  defdelegate basis_title(kind), to: DashboardMetrics

  @doc "Summarizes the portions of a total priced by operator policy."
  @spec cost_parts_text(counters :: map() | nil) :: String.t() | nil
  defdelegate cost_parts_text(counters), to: DashboardMetrics

  @doc "Renders the cost split when a total includes an undeclared price."
  @spec cost_parts(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate cost_parts(assigns), to: DashboardMetrics

  @doc "Groups a dollar amount to the cent without a currency symbol."
  @spec format_usd(amount :: Decimal.t() | number() | String.t()) :: String.t()
  defdelegate format_usd(amount), to: DashboardMetrics

  @doc "Shows a token count or the state of a missing report."
  @spec token_count(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate token_count(assigns), to: DashboardMetrics

  @doc "Exposes the exact value of a compact headline figure on focus or hover."
  @spec metric_number(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate metric_number(assigns), to: DashboardMetrics

  @doc "Groups whole digits and shows a dash for a missing count."
  @spec delimit(count :: integer() | float() | Decimal.t() | String.t() | nil) :: String.t()
  defdelegate delimit(count), to: DashboardMetrics

  @doc "Formats a fraction as a percentage."
  @spec percent(value :: number() | Decimal.t() | nil) :: String.t()
  defdelegate percent(value), to: DashboardMetrics

  @doc "Displays a share or a dash when no share can be computed."
  @spec percent_of(part :: number() | Decimal.t() | nil, whole :: number() | Decimal.t() | nil) ::
          String.t()
  defdelegate percent_of(part, whole), to: DashboardMetrics

  @doc "Shows input and output tokens together with the cache-read share."
  @spec token_tile(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate token_tile(assigns), to: DashboardMetrics

  @doc "Renders the reported token total split by billing tier."
  @spec tier_bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  defdelegate tier_bar(assigns), to: DashboardMetrics

  @doc """
  One labeled value, as a reader reads it: `pull_request` drawn as
  "Pull request", with the taxonomy's own definition on a delayed hover.

  The stored token never moves — it is still what the drill link carries,
  what the DOM id is built from, and what the labeler wrote — so a call site
  keeps using `row.archetype` for those and hands this component the same
  value only for display. `axis` says which closed list the value belongs
  to, because `review` and `other` mean different things on different axes
  (see `IxwayWeb.Terms`).

  A value the axis does not define still renders humanized, just without a
  tip; `nil` renders nothing, so a cell that may be unlabeled needs no guard.
  Omitting `axis` entirely is the same deal, and is how a closed list with no
  written definitions — the durable output kinds, say — still reads as prose.

  The definition is the wrapper's `data-tip`, which `assets/js/popovers.js`
  shows in one shared tooltip in the browser's top layer, so no panel, table
  or scroller around the term can clip it.

  A defined term is reachable without a pointer. The phrase is a focusable
  `role="term"` that opens the tip on keyboard focus (and on a tap), and it
  carries the definition as its `aria-description`, so a screen reader hears
  the meaning on focus without it being read aloud in every table cell the
  phrase appears in. The dotted
  underline is the visible cue that there is something to ask.

  ## Examples

      <.term axis={:archetype} value={row.archetype} />
      <.term axis={:work_product_kind} value={product.kind} class="badge badge-sm" />

  """
  attr :axis, :atom,
    default: nil,
    values: [nil, :activity, :domain, :archetype, :outcome, :work_product_kind, :request_class],
    doc: "the closed list the value belongs to; omitted for a list the taxonomy does not define"

  attr :value, :any, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  @spec term(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def term(assigns) do
    assigns =
      assigns
      |> assign(:text, Terms.label(assigns.axis, assigns.value))
      |> assign(:definition, Terms.definition(assigns.axis, assigns.value))

    ~H"""
    <span :if={is_nil(@definition)} class={@class} {@rest}>{@text}</span>
    <span
      :if={@definition}
      class={["cursor-help", @class]}
      data-tip={@definition}
      {@rest}
    >
      <span
        tabindex="0"
        role="term"
        aria-description={@definition}
        class="rounded-sm underline decoration-dotted decoration-base-content/40 underline-offset-2 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
      >
        {@text}
      </span>
    </span>
    """
  end

  @doc """
  A page's heading.

  One shape for every page, because the alternative was tried: each page grew
  its own arrangement of title, description, and liveness dot, and the dot
  ended up in three different sizes on three different sides of the title.
  The pulse is a claim — *rows arrive here on their own* — and a claim that
  renders differently per page reads as decoration instead.

  Anything that belongs beside the title rather than below it (a count, a
  badge) goes in the `:aside` slot; page-level controls stay outside this
  component, in the row that wraps it.

  What the page is *about* goes in three optional places (R3, R4, R12 of the
  display rules), not in a sentence:

    * `scope` — the scope line under the title, built by `IxwayWeb.ScopeLine`:
      `7d · 3,030 requests · read 14:02 UTC` on a snapshot page,
      `live · 12 backends · updated 14:02:07 UTC` on a streaming one. Its
      times are `<time>` elements the reader's browser localises. A plain
      string still renders as given, for pages not yet moved to the builder.
    * `:info` — a definition or caveat, behind an `<.info>` beside the title.
    * `views` — the page's saved views (`@saved_views`, which
      `IxwayWeb.SavedViews.Hook` assigns on every page that can be saved).
      Renders the saved-view control (`#saved-view-control`) beside the
      title: save, update, revert, rename and delete, and the reader's views
      of this page (ADR-0217). Admitted wherever the page is: it carries no
      `full_dashboard?/1` gate.
    * `ask` — bounded page context available to Search / Ask when the viewer
      has full dashboard access. The drawer displays it as a chip.

  The inner block (a description sentence) is deprecated: use `scope` and
  `:info`. It still renders until the page sweeps have moved off it.

  ## Examples

      <.page_heading
        title="Sessions"
        scope={ScopeLine.read(@filter, {@total, "session"}, @read_at)}
      >
        <:info label="About sessions">Grouped by the session id the client asserted.</:info>
      </.page_heading>

      <.page_heading title="Backends" live scope={ScopeLine.live({length(@backends), "backend"}, @now)} />

  """
  attr :heading_tag, :string, default: "h1", values: ~w(h1 h2 h3 h4 h5 h6)
  attr :title, :string, required: true
  attr :live, :boolean, default: false, doc: "show the pulse that marks a self-updating page"
  attr :id, :string, default: nil, doc: "id for the liveness dot"
  attr :class, :any, default: nil

  attr :scope, :any,
    default: nil,
    doc: "the scope line: `IxwayWeb.ScopeLine.read/4` or `live/3` (safe HTML), or a plain string"

  attr :ask, :any,
    default: nil,
    doc: "page context (map or keyword of short strings) for the Ask drawer"

  attr :current_scope, :any,
    default: nil,
    doc: "the viewer's scope; controls which page context Search / Ask can attach"

  attr :views, :map,
    default: nil,
    doc: "the page's `@saved_views`; nil draws no saved-view control"

  slot :guide, doc: "page documentation next to the title"

  slot :aside, doc: "rendered beside the title"

  slot :info, doc: "a definition or caveat, drawn as an (i) beside the title" do
    attr :label, :string
  end

  slot :inner_block, doc: "deprecated: the description under the title; use `scope` and `:info`"

  @spec page_heading(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def page_heading(assigns) do
    assigns = assign(assigns, :ask_context, ask_context(assigns.ask, assigns.current_scope))

    ~H"""
    <div class={["min-w-0", @class]}>
      <span
        :if={@ask_context}
        id="page-ask-context"
        hidden
        phx-hook=".PageAskContext"
        data-page-ask-context={Jason.encode!(@ask_context)}
      />
      <%!-- Wraps so a narrow screen puts the aside under the title instead of
           squeezing the title to nothing. --%>
      <div class="ix-page-title-row flex flex-wrap items-center gap-x-2 gap-y-1">
        <.dynamic_tag
          tag_name={@heading_tag}
          class="max-w-full truncate text-xl font-semibold tracking-tight"
        >
          {@title}
        </.dynamic_tag>
        <span :if={@live} id={@id} class="ix-live" aria-hidden="true"></span>
        {render_slot(@guide)}
        <.info :for={info <- @info} label={info[:label] || "About #{@title}"}>
          {render_slot(info)}
        </.info>
        {render_slot(@aside)}
        <IxwayWeb.SavedViewComponents.heading_control :if={@views} views={@views} />
      </div>
      <p :if={@scope} class="page-scope mt-0.5 text-xs tabular-nums text-base-content/60">{@scope}</p>
      <p :if={@inner_block != []} class="text-sm text-base-content/60">
        {render_slot(@inner_block)}
      </p>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PageAskContext">
      export default {
        mounted() { this.changed() },
        updated() { this.changed() },
        changed() {
          const current = this.el.dataset.pageAskContext
          if (this.previous !== current) {
            this.previous = current
            window.dispatchEvent(new Event("ixway:page-ask-context"))
          }
        }
      }
    </script>
    """
  end

  # Only what a drawer may be told: short scalar values under string keys. nil
  # when there is no context, or the viewer has no drawer to open.
  defp ask_context(nil, _scope), do: nil

  defp ask_context(ask, scope) do
    context =
      for {key, value} <- Enum.take(Enum.to_list(ask), 8),
          is_binary(value) or is_number(value),
          into: %{},
          do: {to_string(key), value}

    if map_size(context) > 0 and AccessPolicy.full_dashboard?(scope), do: context
  end

  attr :id, :string, required: true
  attr :href, :string, required: true

  @spec guide_button(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def guide_button(assigns) do
    ~H"""
    <.link
      id={@id}
      href={@href}
      target="_blank"
      aria-label="Open page documentation in a new tab"
      title="Open page documentation"
      class="ix-guide-button"
    >
      <.icon name="hero-book-open" class="size-4" />
    </.link>
    """
  end

  @doc """
  A definition or caveat behind a small (i), instead of a sentence on the page.

  The button is focusable and named by `label`. The popover opens on hover,
  keyboard focus and tap, and closes on Escape, on blur and on a tap
  elsewhere. It is a `popover="manual"` element, so it renders in the top
  layer and no table's overflow, panel's corners or dialog clips it;
  `assets/js/popovers.js` opens it and places it against the button.

  `align` says which edge of the (i) the popover hangs from: `:start` opens
  rightwards (a title), `:end` leftwards (a right-hand table header or panel
  action). It opens below the button, above it near the bottom of the
  viewport.

  ## Examples

      <.info label="About unpriced requests">
        Requests whose model has no price are counted, never costed.
      </.info>

  """
  attr :label, :string, required: true, doc: "the button's accessible name"
  attr :align, :atom, default: :start, values: [:start, :end]

  attr :id, :string,
    default: nil,
    doc: "id for the popover, so the button can describe itself by it"

  attr :class, :any, default: nil
  slot :inner_block, required: true

  @spec info(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def info(assigns), do: IxwayWeb.CoreComponents.info_popover(assigns)

  @doc """
  A collapsed `<details>` for texty detail: methodology, caveats, long lists.

  Native `<details>`, so it is keyboard-operable with no hook; its open state
  belongs to the reader (`assets/js/disclosures.js`). Use it for what does not
  fit an (i); never for the only evidence on a page.

  ## Examples

      <.disclosure summary="How this is computed" count={3}>
        Tokens are weighted by provider usage.
      </.disclosure>
  """
  attr :summary, :string, required: true
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :open, :boolean, default: false
  attr :count, :any, default: nil, doc: "a small badge in the summary: an integer or string"
  attr :rest, :global
  slot :inner_block, required: true

  @spec disclosure(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def disclosure(assigns) do
    ~H"""
    <details id={@id} open={@open} class={["ix-disclosure", @class]} {@rest}>
      <summary>
        <.icon name="hero-chevron-right-micro" class="ix-disclosure-chev" />
        <span>{@summary}</span>
        <span :if={@count not in [nil, ""]} class="ix-disclosure-count">{@count}</span>
      </summary>
      <div class="ix-disclosure-body">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc """
  A compact definition list: several facts about one thing, in place of a
  sentence that joins them. Pass `"—"` for an absent value, never 0.

  ## Examples

      <.fact_list>
        <:item label="Tier">premium</:item>
        <:item label="Floor" hint="requested">large</:item>
      </.fact_list>
  """
  attr :class, :any, default: nil
  attr :rest, :global

  slot :item, required: true do
    attr :label, :string, required: true
    attr :hint, :string
  end

  @spec fact_list(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def fact_list(assigns) do
    ~H"""
    <dl class={["ix-facts", @class]} {@rest}>
      <div :for={item <- @item} class="ix-facts-item">
        <dt>{item.label}</dt>
        <dd>
          {render_slot(item)}
          <span :if={item[:hint]} class="ix-facts-hint">{item.hint}</span>
        </dd>
      </div>
    </dl>
    """
  end

  @doc """
  A row editor in a native modal dialog, or an inline creation form.

  The hook opens the dialog in the browser's top layer, retains focus across
  patches, and guards dismissal of changed fields. Save/cancel remain owned
  by the calling LiveView; validation failures must leave `modal` true.
  """
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :modal, :boolean, default: true
  attr :open, :boolean, default: false
  attr :plain, :boolean, default: false
  attr :cancel, Phoenix.LiveView.JS, default: %Phoenix.LiveView.JS{}
  attr :staged, :boolean, default: false, doc: "the dialog opens with unsaved changes"

  attr :guard_discard, :boolean,
    default: true,
    doc: "ask before closing over typed changes; false when every change stages as it is made"

  attr :return_focus, :string, default: nil, doc: "trigger id for an editor reopened from review"
  attr :cancel_id, :string, default: nil

  attr :cancel_label, :string,
    default: "Cancel",
    doc: "the dismiss button's word; a read-only dialog says \"Close\""

  attr :error, :string, default: nil

  attr :narrow, :boolean,
    default: false,
    doc: "the card's 36rem, for a dialog of a field or two rather than a wide editor"

  slot :inner_block, required: true

  @spec editor_surface(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def editor_surface(assigns) do
    ~H"""
    <dialog
      :if={@modal}
      id={@id}
      phx-hook="EditDialog"
      data-editor-staged={@staged && "true"}
      data-editor-unguarded={!@guard_discard && "true"}
      data-editor-trigger={@return_focus}
      aria-labelledby={@id <> "-title"}
      aria-describedby={@subtitle && @id <> "-description"}
      class={[
        "ix-dialog m-auto w-[calc(100%-2rem)]! max-h-[calc(100dvh-2rem)] p-0 text-base-content backdrop:bg-black/50",
        if(@narrow, do: "max-w-xl", else: "max-w-4xl")
      ]}
    >
      <header class="sticky top-0 z-20 border-b border-base-300 bg-base-100">
        <div class="flex items-start justify-between gap-4 px-5 py-4">
          <div class="min-w-0">
            <h2 id={@id <> "-title"} tabindex="-1" class="ix-dialog-title break-words">
              {@title}
            </h2>
            <p :if={@subtitle} id={@id <> "-description"} class="mt-1 text-sm text-base-content/65">
              {@subtitle}
            </p>
          </div>
          <button
            id={@cancel_id || @id <> "-cancel"}
            type="button"
            class="btn btn-ghost btn-sm shrink-0"
            data-editor-cancel
            phx-click={@cancel}
          >{@cancel_label}</button>
        </div>
        <div
          id={@id <> "-discard"}
          phx-update="ignore"
          hidden
          data-editor-discard
          role="alert"
          class="border-t border-base-300 bg-base-200 px-5 py-4"
        >
          <p class="text-sm font-medium">Discard your unsaved changes?</p>
          <div class="mt-3 flex flex-wrap gap-2">
            <button type="button" class="btn btn-sm" data-editor-keep>Keep editing</button>
            <button
              type="button"
              class="btn btn-error btn-outline btn-sm"
              data-editor-confirm
              phx-click={@cancel}
            >Discard changes</button>
          </div>
        </div>
      </header>
      <div class="p-5">
        <p :if={@error} data-editor-error tabindex="-1" role="alert" class="alert alert-error mb-4">
          {@error}
        </p>
        {render_slot(@inner_block)}
      </div>
    </dialog>
    <div :if={!@modal && @plain} id={@id} class="border-t border-base-300 p-4">
      <h3 class="mb-4 text-sm font-semibold">{@title}</h3>
      {render_slot(@inner_block)}
    </div>
    <details :if={!@modal && !@plain} id={@id} open={@open} class="border-t border-base-300 p-4">
      <summary class="cursor-pointer text-sm font-medium">{@title}</summary>
      {render_slot(@inner_block)}
    </details>
    """
  end

  @doc """
  A titled content panel.

  The subtitle is scope ("By model · 7d"), not methodology; when it is a plain
  string it also rides as the element's `title`, so a truncated one can be
  read. Definitions go in the `:info` slot, an (i) in the header.
  """
  attr :title, :string, default: nil
  attr :subtitle, :any, default: nil
  attr :class, :any, default: nil
  attr :collapsible, :boolean, default: false
  attr :collapsed, :boolean, default: false
  attr :toggle_event, :string, default: "toggle_panel"
  attr :toggle_value, :string, default: nil, doc: "which panel, when a page has several"
  attr :rest, :global
  attr :viz, :string, default: nil, doc: "ID of the visualization controlled by this panel header"

  attr :viz_default, :string,
    values: ~w(chart table),
    default: "chart",
    doc: "the view it opens on"

  slot :actions

  slot :info, doc: "a definition or caveat, drawn as an (i) in the header" do
    attr :label, :string
  end

  slot :inner_block, required: true

  @spec panel(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def panel(assigns) do
    check_subtitle!(assigns.subtitle)

    assigns =
      assign(assigns, :subtitle_title, if(is_binary(assigns.subtitle), do: assigns.subtitle))

    ~H"""
    <section
      class={["ix-panel rounded-box", @class]}
      {@rest}
    >
      <header
        :if={@title}
        class="ix-panel-head"
      >
        <%!--
          The whole heading is the target when a panel collapses, not a small
          chevron beside it — the affordance a reader aims at should be the
          thing that says what will happen.
        --%>
        <button
          :if={@collapsible}
          type="button"
          id={@toggle_value && "toggle-#{@toggle_value}"}
          phx-click={@toggle_event}
          phx-value-panel={@toggle_value}
          aria-expanded={to_string(!@collapsed)}
          class="flex min-w-0 flex-1 cursor-pointer items-center gap-2 text-left"
        >
          <.icon
            name={if @collapsed, do: "hero-chevron-right", else: "hero-chevron-down"}
            class="size-4 shrink-0 text-base-content/50"
          />
          <span class="min-w-0">
            <span class="ix-panel-title block truncate">{@title}</span>
            <span :if={@subtitle} class="ix-panel-sub block truncate" title={@subtitle_title}>
              {@subtitle}
            </span>
          </span>
        </button>

        <div :if={!@collapsible} class="min-w-0 flex-1">
          <h2 class="ix-panel-title truncate">{@title}</h2>
          <p :if={@subtitle} class="ix-panel-sub truncate" title={@subtitle_title}>{@subtitle}</p>
        </div>
        <.info :for={info <- @info} label={info[:label] || "About #{@title}"}>
          {render_slot(info)}
        </.info>
        <div :if={@actions != []} class="flex shrink-0 items-center gap-2">
          {render_slot(@actions)}
        </div>
        <IxwayWeb.Viz.display_switch :if={@viz} id={@viz} label={@title} default={@viz_default} />
      </header>
      <%!--
        Hidden rather than unrendered: a collapsed table keeps its place in the
        DOM, so re-opening it does not re-run the stream and the browser keeps
        the scroll position the reader had.
      --%>
      <div class={@collapsed && "hidden"}>{render_slot(@inner_block)}</div>
    </section>
    """
  end

  # Set in config/test.exs only: a subtitle is scope, not prose (design-system
  # R1), so the suite fails on one that has grown into a sentence. The limit
  # lives inside the branch: defined outside it, a prod compile (strict off)
  # warns that it is unused, and the release build compiles warnings-as-errors.
  if Application.compile_env(:ixway, [__MODULE__, :strict_subtitles], false) do
    @panel_subtitle_words 6

    defp check_subtitle!(subtitle) when is_binary(subtitle) do
      # A custom window ("between 2026-07-01 00:00 UTC and 2026-08-01 00:00 UTC",
      # or `Filters.window_short/1`'s "Jul 1, 00:00 – Aug 1, 00:00 UTC",
      # "since Aug 2, 12:00 UTC", "Nov 2026") is one word: the scope line
      # cannot shorten an arbitrary range.
      words =
        subtitle
        |> String.replace(
          ~r/(?:between )?\d{4}-\d\d-\d\d(?: \d\d:\d\d(?: UTC)?)?(?: and \d{4}-\d\d-\d\d(?: \d\d:\d\d(?: UTC)?)?)?/,
          "T"
        )
        |> String.replace(
          ~r/(?:(?:since|before) )?[A-Z][a-z]{2} \d{1,2}, \d\d:\d\d(?: UTC)?(?: – [A-Z][a-z]{2} \d{1,2}, \d\d:\d\d(?: UTC)?)?/,
          "T"
        )
        |> String.replace(~r/\b[A-Z][a-z]{2} \d{4}\b/, "T")
        |> String.split()
        |> Enum.count(&String.match?(&1, ~r/[[:alnum:]]/u))

      if words > @panel_subtitle_words do
        raise ArgumentError,
              "panel subtitle is #{words} words (max #{@panel_subtitle_words}); " <>
                "keep scope in the subtitle and move prose to :info: #{inspect(subtitle)}"
      end
    end

    defp check_subtitle!(_subtitle), do: :ok
  else
    defp check_subtitle!(_subtitle), do: :ok
  end

  @doc """
  A value as a DOM id fragment, preserving case and underscores.

  Use where the fragment has to stay legible as the value a filter carries —
  a chip id reading `ixway_extraction` names the class the URL names. Runs of
  anything else collapse to a single underscore, which is what keeps a dotted
  join name (`session.archetype`) from reading as an id plus a class.
  """
  @spec dom_id(term()) :: String.t()
  def dom_id(nil), do: "none"
  def dom_id(value), do: value |> to_string() |> String.replace(~r/[^A-Za-z0-9_-]+/, "_")

  @doc """
  A value as a lowercase, hyphenated DOM id fragment.

  Use for prose-shaped values — a repository path, a group heading — where the
  fragment is read by a person more often than it is matched against a URL.
  """
  @spec dom_slug(term()) :: String.t()
  def dom_slug(nil), do: "none"

  def dom_slug(value),
    do: value |> to_string() |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")

  @doc """
  `dom_slug/1` of each of several values that share one id space (a list's
  rows), by value: a slug two of them share (`gpt-4.1` and `gpt-4-1`) is
  told apart by a short stable hash of each value; every other keeps its
  plain slug.
  """
  @spec dom_slugs(values :: [String.t()]) :: %{String.t() => String.t()}
  def dom_slugs(values) do
    values
    |> Enum.uniq()
    |> Enum.group_by(&dom_slug/1)
    |> Enum.flat_map(fn
      {slug, [value]} -> [{value, slug}]
      {slug, alike} -> for value <- alike, do: {value, slug <> "-" <> short_hash(value)}
    end)
    |> Map.new()
  end

  defp short_hash(value),
    do: :erlang.phash2(value, 0xFFFFFF) |> Integer.to_string(36) |> String.downcase()

  @doc """
  How a number was arrived at.

  Exact methods render plainly; estimates are desaturated and dashed. The
  visual difference is the point — an estimate that looks like a measurement
  is worse than no number.
  """
  attr :method, :string, required: true
  attr :class, :any, default: nil

  @spec provenance(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def provenance(assigns) do
    ~H"""
    <span
      class={[
        "badge badge-xs font-mono",
        if(exact_method?(@method),
          do: "badge-ghost",
          else: "badge-ghost border-dashed opacity-60"
        ),
        @class
      ]}
      title={provenance_title(@method)}
    >
      {@method || "unknown"}
    </span>
    """
  end

  @exact ~w(usage_exact delta_exact cache_zone_exact image_formula count_tokens)

  @doc """
  Whether a number with this method was measured rather than inferred.

  Public because the flame graph asks the same question of a whole subtree —
  a frame is drawn as an estimate when most of what it contains is one — and
  two lists of exact methods that drift apart is exactly the failure the
  provenance distinction exists to prevent.

  A residual and a missing method are both non-exact on purpose: neither was
  measured, so neither may render with a measurement's confidence.
  """
  @spec exact_method?(method :: String.t() | nil) :: boolean()
  def exact_method?(method), do: method in @exact

  @doc "What a provenance method means, in a sentence."
  @spec provenance_title(method :: String.t() | nil) :: String.t()
  def provenance_title("usage_exact"), do: "Billed by the provider — exact"
  def provenance_title("delta_exact"), do: "Exact: differenced over a verified prefix"
  def provenance_title("cache_zone_exact"), do: "Exact: pinned by a single-block cache zone"
  def provenance_title("image_formula"), do: "Computed from image dimensions"
  def provenance_title("count_tokens"), do: "Measured by the provider's token counter"
  def provenance_title("estimate"), do: "Estimated from character length — approximate"
  def provenance_title("repeat"), do: "Repeated content on an unchainable call — attributed zero"

  def provenance_title("unplaced"),
    do: "Attributed tokens without a conversation placement; may include estimated shares"

  def provenance_title("residual"),
    do: "Reported billed total minus its reported billing components"

  def provenance_title(nil), do: "No provenance recorded"
  def provenance_title(other), do: other

  @doc """
  A status: glyph and word, coloured by outcome only (ok, consequence,
  failure, in flight; anything else neutral), with its meaning on hover.

  `kind` picks the entity's vocabulary (`IxwayWeb.StatusVocabulary`). The
  default, `:request`, is a request's outcome as `IxwayWeb.RequestOutcome`
  words it: pass the row's `error` where the page has it, so a
  `gateway_error` whose error names a limit reads "Refused · 429 · RPM
  limit" in amber rather than as a red fault.

      <.status_badge status={r.status} error={r.error} http_status={r.http_status} />
      <.status_badge kind={:backend_health} status="degraded" />   ↷ Degraded
      <.status_badge kind={:run} status={row.status_code} />        ✕ Error
      <.status_badge kind={:job} status={row.state} />              ◌ Running
      <.status_badge kind={:document} status={doc.state} />         ✓ Active

  A value the vocabulary does not know renders neutral, humanised ("On
  hold"); nil renders `—`. It only paints the value it is given: health,
  for instance, comes from the page's existing error-rate reading.
  Lifecycle and categories are `chip/1`, not a status.
  """
  attr :status, :any,
    required: true,
    doc:
      "the stored value: a string, atom or (for `:run`) the span status code 0 / 1 / 2. For `:attempt`, the kind or the whole outcome map"

  attr :kind, :atom,
    default: :request,
    values: [:request, :backend_health, :run, :job, :document, :connection, :attempt],
    doc: "the entity whose vocabulary names `status`"

  attr :http_status, :integer, default: nil, doc: "`:request` only: shown after the word"
  attr :error, :map, default: nil, doc: "`:request` only: the row's error map"
  attr :detail, :string, default: nil, doc: "a short fact after a middle dot (\"12.3% errors\")"
  attr :id, :string, default: nil

  @spec status_badge(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def status_badge(%{kind: :request} = assigns) do
    outcome = IxwayWeb.RequestOutcome.describe(assigns.status, assigns.error)
    assigns = assign(assigns, :outcome, outcome)

    ~H"""
    <span
      id={@id}
      class={["badge badge-sm gap-1 whitespace-nowrap", @outcome.class]}
      title={@outcome.gloss}
      data-outcome={@outcome.kind}
    >
      {@outcome.label}
      <span :if={@http_status} class="font-medium">· {@http_status}</span>
      <span :if={@outcome.detail}>· {@outcome.detail}</span>
      <span :if={@detail}>· {@detail}</span>
    </span>
    """
  end

  def status_badge(assigns) do
    assigns =
      assign(assigns, :state, IxwayWeb.StatusVocabulary.describe(assigns.kind, assigns.status))

    ~H"""
    <span
      id={@id}
      class={["badge badge-sm gap-1 whitespace-nowrap", @state.class]}
      title={@state.gloss}
      data-outcome={@state.tone}
      data-kind={@kind}
      data-status={@state.value}
    >
      {@state.label}
      <span :if={@detail}>· {@detail}</span>
    </span>
    """
  end

  @doc """
  A neutral chip for a lifecycle state or a category: a backend's
  `ready` / `draining` / `diverting`, an engine, provider, location or
  document kind. Never a status colour: it states what something is, not
  how it went.

      <.chip value={backend.lifecycle} />     Draining
      <.chip value={doc.kind} />              Tariff
      <.chip>via openrouter</.chip>

  `value` is humanised (`admission_closed` → "Admission closed") and kept
  raw in `data-value`; nil reads `—`. The inner block, when given, is shown
  as written instead.
  """
  attr :value, :any, default: nil, doc: "a stored token, humanised for display"
  attr :id, :string, default: nil
  attr :title, :string, default: nil, doc: "the chip's meaning on hover"
  attr :class, :any, default: nil, doc: "extra classes, e.g. `font-mono` for an identifier"
  attr :rest, :global
  slot :inner_block, doc: "literal text in place of the humanised `value`"

  @spec chip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def chip(assigns) do
    assigns =
      assign(assigns,
        raw: assigns.value && to_string(assigns.value),
        text: chip_text(assigns.value)
      )

    ~H"""
    <span
      id={@id}
      class={["badge badge-ghost badge-sm whitespace-nowrap", @class]}
      title={@title}
      data-chip
      data-value={@raw}
      {@rest}
    >
      <%= if @inner_block != [] do %>
        {render_slot(@inner_block)}
      <% else %>
        {@text}
      <% end %>
    </span>
    """
  end

  defp chip_text(nil), do: "—"
  defp chip_text(value), do: value |> to_string() |> Terms.humanize()

  @doc """
  How sure a reading is (`exact`, `inferred`, `reported`) as one neutral
  badge. Confidence is a level, not an outcome, so it carries no status
  colour. With `patch` it is a link that narrows the page; without it, a span.

      <.confidence_badge id="output-confidence" confidence={@output.confidence} />
  """
  attr :confidence, :string, default: nil
  attr :id, :string, default: nil
  attr :patch, :string, default: nil, doc: "when given, the badge links here"
  attr :title, :string, default: nil, doc: "what the level means, on hover"

  @spec confidence_badge(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def confidence_badge(%{confidence: nil} = assigns), do: ~H|<span id={@id}>—</span>|

  def confidence_badge(%{patch: nil} = assigns) do
    ~H"""
    <span id={@id} class="badge badge-ghost badge-sm" title={@title} data-confidence={@confidence}>
      {@confidence}
    </span>
    """
  end

  def confidence_badge(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@patch}
      class="badge badge-ghost badge-sm"
      title={@title}
      data-confidence={@confidence}
    >
      {@confidence}
    </.link>
    """
  end

  @doc """
  The one local / cloud indicator: a chip with a swatch in the reserved
  `route-local` or `route-cloud` colour and the word, readable in both
  themes. A side that is not known is its own neutral state (`—`, no
  colour), never folded into cloud.

      <.route_chip side={:local} />    ▪ Local
      <.route_chip side={:cloud} />    ▪ Cloud
      <.route_chip side={nil} />       —

  The page decides the side from what it already holds (for a backend,
  `engine == :cloud`); the chip only paints it. `route-local` and
  `route-cloud` are reserved for this chip and the Gateway traffic map.
  """
  attr :side, :any,
    required: true,
    doc: "`:local`, `:cloud` (atom or string); anything else, nil included, is unknown"

  attr :id, :string, default: nil
  attr :class, :any, default: nil

  @spec route_chip(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def route_chip(assigns) do
    assigns = assign(assigns, :route, route_side(assigns.side))

    ~H"""
    <span
      id={@id}
      class={["ix-route-chip", "is-#{@route}", @class]}
      data-side={@route}
      title={route_title(@route)}
    >
      {route_word(@route)}
    </span>
    """
  end

  defp route_side(side) when side in [:local, "local"], do: "local"
  defp route_side(side) when side in [:cloud, "cloud"], do: "cloud"
  defp route_side(_side), do: "unknown"

  defp route_word("local"), do: "Local"
  defp route_word("cloud"), do: "Cloud"
  defp route_word(_unknown), do: "—"

  defp route_title("local"), do: "Served by a local engine"
  defp route_title("cloud"), do: "Served by a cloud provider"
  defp route_title(_unknown), do: "Local or cloud is not known"

  @doc """
  "Last request failed" as a fact, not a status: the words, when (in the
  reader's zone; the clock alone when it was today relative to `now`) and
  an optional short detail such as the HTTP status. A neutral chip by
  default, or a muted line with `as={:line}`; `href` links the words to
  the failed request.

      <.last_failure at={contact.at} now={@now} detail="502" />
        Last request failed 14:03:07 UTC · 502

  The page passes what it read about the most recent request; this
  decides nothing about health.
  """
  attr :at, :any, default: nil, doc: "when the failed request happened; nil omits the time"
  attr :now, :any, default: nil, doc: "the page's clock: a failure today shows the time only"
  attr :detail, :string, default: nil, doc: "a short fact after a middle dot (\"502\")"
  attr :href, :string, default: nil
  attr :as, :atom, default: :chip, values: [:chip, :line]
  attr :id, :string, default: nil

  @spec last_failure(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def last_failure(assigns) do
    assigns = assign(assigns, :form, failure_form(assigns.at, assigns.now))

    ~H"""
    <span
      id={@id}
      class={[
        @as == :chip && "badge badge-ghost badge-sm gap-1 whitespace-nowrap",
        @as == :line && "text-sm text-base-content/70"
      ]}
      data-fact="last-failure"
    >
      <.link :if={@href} navigate={@href} class="link link-hover">Last request failed</.link>
      <span :if={!@href}>Last request failed</span>
      <span :if={@at}>{IxwayWeb.TimeText.display(@at, @form)}</span>
      <span :if={@detail}>· {@detail}</span>
    </span>
    """
  end

  defp failure_form(%DateTime{} = at, %DateTime{} = now) do
    if DateTime.to_date(at) == DateTime.to_date(now), do: :clock, else: :short
  end

  defp failure_form(_at, _now), do: :short

  @doc """
  What a page shows when it has nothing to show, and why.

  Every empty state names one `reason`, which sets its mark and what it
  offers next (`docs/design-system.md`, "Information density"):

    * `:filtered` — the filters exclude everything. Offers "Clear filters"
      (the page's `clear_event`) unless an `:action` replaces it.
    * `:window` — nothing in the time window. The window picker is the
      action; an `:action` may widen it.
    * `:none_yet` — nothing has arrived or been set up. One setup action.
    * `:pending` — the answer is still being derived. Says when, at most.
    * `:withheld` — the data exists but is not disclosed or not captured.
      One sentence on why.
    * `:none` — nothing happened, and that is the answer.

  The body is one short sentence; `IxwayWeb.DisplayRulesTest` holds it.
  `IxwayWeb.Filters.empty_reason/2` picks `:filtered` or `:window` for a
  filtered page.
  """
  @reasons ~w(filtered window none_yet pending withheld none)a
  @reason_icons %{
    filtered: "hero-funnel",
    window: "hero-calendar",
    none_yet: "hero-inbox",
    pending: "hero-clock",
    withheld: "hero-eye-slash",
    none: "hero-minus-circle"
  }

  attr :reason, :atom, required: true, values: @reasons
  attr :title, :string, required: true
  attr :id, :string, default: nil
  attr :icon, :string, default: nil, doc: "overrides the reason's mark"
  attr :clear_event, :any, default: "clear", doc: "the page's clear-filters event; nil for none"
  slot :inner_block, doc: "one short sentence"
  slot :action, doc: "the one next action; replaces a `:filtered` state's Clear filters"

  @spec empty_state(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def empty_state(assigns) do
    assigns = assign(assigns, :mark, assigns.icon || Map.fetch!(@reason_icons, assigns.reason))

    ~H"""
    <div id={@id} class="ix-empty" data-reason={@reason}>
      <span class="ix-empty-mark" aria-hidden="true">
        <.icon name={@mark} class="size-5" />
      </span>
      <p class="ix-empty-title">{@title}</p>
      <div :if={@inner_block != []} class="ix-empty-body text-base-content/60">
        {render_slot(@inner_block)}
      </div>
      <div :if={@action != []} class="ix-empty-body">{render_slot(@action)}</div>
      <button
        :if={@action == [] and @reason == :filtered and @clear_event}
        type="button"
        phx-click={@clear_event}
        class="link link-primary text-sm"
      >
        Clear filters
      </button>
    </div>
    """
  end

  @doc """
  A column header that sorts its table.

  Clicking a new column sorts by it in the direction that column starts in —
  descending for numbers and times, because "which was biggest" and "which was
  most recent" are what a reader asks first; ascending for names. Clicking the
  active column reverses it.

  The arrow renders only on the active column. An arrow on every header is a
  row of noise that says nothing about which one is in effect.

  `aria-sort` sits on the `<th>`, where the ARIA spec reads it (it is a
  property of a column header, and a screen reader ignores it on a button),
  and every header says `scope="col"`.
  """
  attr :label, :string, required: true
  attr :field, :atom, required: true
  attr :table, :string, required: true
  attr :sort, :any, required: true, doc: "the `{field, direction}` in effect"
  attr :align, :string, default: "left", values: ~w(left right center)
  attr :event, :string, default: "sort"
  attr :target, :any, default: nil, doc: "the `phx-target`, when a component owns the sort"
  attr :hint, :string, default: nil, doc: "what the column means, on hover and to assistive tech"

  @spec sort_header(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def sort_header(assigns) do
    {field, direction} = assigns.sort
    assigns = assign(assigns, active?: field == assigns.field, direction: direction)

    ~H"""
    <th
      scope="col"
      aria-sort={aria_sort(@active?, @direction)}
      class={[@align == "right" && "text-right", @align == "center" && "text-center"]}
    >
      <button
        id={"sort-#{@table}-#{@field}"}
        type="button"
        phx-click={@event}
        phx-target={@target}
        phx-value-table={@table}
        phx-value-field={@field}
        title={@hint}
        class={
          [
            # `cursor-pointer` explicitly: daisyUI's `.btn` sets it, and these two
            # controls are deliberately not buttons in that sense — a bare
            # `<button>` inherits the default arrow and reads as inert.
            "inline-flex cursor-pointer items-center gap-1 whitespace-nowrap hover:text-base-content",
            @active? && "font-semibold text-base-content",
            !@active? && "text-base-content/70"
          ]
        }
      >
        {@label}
        <.icon
          :if={@active?}
          name={if @direction == :asc, do: "hero-chevron-up", else: "hero-chevron-down"}
          class="size-3"
        />
      </button>
    </th>
    """
  end

  defp aria_sort(false, _direction), do: "none"
  defp aria_sort(true, :asc), do: "ascending"
  defp aria_sort(true, :desc), do: "descending"

  @doc """
  Applies a `{field, direction}` to rows, keeping unknowns at the bottom.

  Unknowns sort last in **both** directions rather than being treated as a
  smallest value. A request with no TTFT recorded has not got the lowest one —
  it has none, and letting it head the ascending list would answer "which was
  fastest" with a row that was never measured.
  """
  @spec sort_rows(rows :: [row], sort :: {atom(), :asc | :desc}, keyer :: (row, atom() -> term())) ::
          [row]
        when row: term()
  def sort_rows(rows, {field, direction}, keyer) do
    {known, unknown} = Enum.split_with(rows, &(keyer.(&1, field) != nil))

    Enum.sort_by(known, &keyer.(&1, field), direction) ++ unknown
  end

  @doc """
  Reduces a click on a column to the sort it should produce.

  Clicking the active column reverses it; clicking another starts it in that
  column's own natural direction.
  """
  @spec next_sort(current :: {atom(), :asc | :desc}, field :: atom(), natural :: :asc | :desc) ::
          {atom(), :asc | :desc}
  def next_sort({field, :desc}, field, _natural), do: {field, :asc}
  def next_sort({field, :asc}, field, _natural), do: {field, :desc}
  def next_sort(_current, field, natural), do: {field, natural}

  @doc """
  A short identifier: monospace, truncated, full value on hover — and, given
  an `href`, the anchor to the thing it names.

  The chip *is* the link rather than being wrapped in one, so every session
  cell on the dashboard is keyboard-reachable and middle-clickable through
  one component (ADR-0064's rule that the identity cell is a real anchor).
  `nil` renders the plain chip: a missing target is a fact about the row,
  not a broken link.
  """
  attr :value, :any, required: true
  attr :length, :integer, default: 8
  attr :class, :any, default: nil
  attr :id, :string, default: nil
  attr :href, :string, default: nil, doc: "where the id drills to; nil renders no link"

  attr :row_link, :boolean,
    default: false,
    doc: "marks the link as its table row's click target (`data-row-link`)"

  @spec short_id(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def short_id(assigns) do
    assigns =
      assign(assigns, :classes, [
        # `text-base-content` is not redundant with `bg-base-200`: a component
        # that sets its own background must set its own foreground too, or it
        # inherits whatever the container established. Inside an `alert-info`
        # that inherited colour is `--color-info-content` — near-white in the
        # light theme — which rendered this as white-on-light-grey.
        "rounded bg-base-200 px-1.5 py-0.5 font-mono text-xs text-base-content",
        assigns.class
      ])

    ~H"""
    <span :if={is_nil(@value)} class="text-base-content/30">—</span>
    <.link
      :if={@value && @href}
      id={@id}
      navigate={@href}
      data-row-link={@row_link}
      title={@value}
      class={["link link-hover", @classes]}
    >
      {String.slice(to_string(@value), 0, @length)}
    </.link>
    <span :if={@value && is_nil(@href)} id={@id} title={@value} class={@classes}>
      {String.slice(to_string(@value), 0, @length)}
    </span>
    """
  end

  @doc """
  A row's trailing action cell, saying what kind of drill it is: an arrow
  for the entity's own page, a magnifying glass for a dashboard narrowed to
  the row.

  One glyph pair everywhere in place of the ad-hoc "Inspect" / "Open"
  buttons, so a reader learns it once. `nil` renders an inert dash — the
  row is real, its target is not (a request still in flight, a product with
  no turn) — and never a link to nowhere.
  """
  attr :href, :string, required: true, doc: "from `IxwayWeb.Drill.to/2`; nil renders no link"
  attr :kind, :atom, required: true, values: [:detail, :scope]
  attr :label, :string, required: true, doc: "the accessible name: \"Open request\""
  attr :id, :string, default: nil, doc: "`\"\#{row_id}-drill\"` by convention"
  attr :class, :any, default: nil

  attr :row_link, :boolean,
    default: true,
    doc:
      "marks the link as its table row's click target (`data-row-link`); " <>
        "false on a row whose subject is another link"

  @spec drill(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def drill(assigns) do
    ~H"""
    <.link
      :if={@href}
      id={@id}
      navigate={@href}
      data-row-link={@row_link}
      aria-label={@label}
      title={@label}
      class={["btn btn-ghost btn-xs", @class]}
    >
      <.icon
        name={if @kind == :detail, do: "hero-arrow-right", else: "hero-magnifying-glass"}
        class="size-3.5"
      />
    </.link>
    <span :if={is_nil(@href)} id={@id} class="text-xs text-base-content/30" title={@label}>—</span>
    """
  end

  @doc """
  A duration in milliseconds, or an em dash when it was never measured.

  Read by `IxwayWeb.DurationText.format/1`, the dashboard's one duration rule.
  """
  attr :ms, :any, default: nil
  attr :class, :any, default: nil

  @spec duration(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def duration(assigns) do
    ~H"""
    <span :if={is_nil(@ms)} class="text-base-content/30">—</span>
    <span :if={not is_nil(@ms)} class={["tabular-nums", @class]}>{format_ms(@ms)}</span>
    """
  end

  defp format_ms(ms) when is_number(ms), do: DurationText.format(ms)
  defp format_ms(other), do: to_string(other)
end
