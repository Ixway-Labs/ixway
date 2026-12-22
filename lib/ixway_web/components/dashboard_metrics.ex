defmodule IxwayWeb.DashboardMetrics do
  @moduledoc "Dashboard amounts, counters and stat tiles with explicit unknown, estimated and unpriced states."

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1, info_popover: 1]

  alias Ixway.Observe.CostParts
  alias IxwayWeb.Metric

  @doc """
  A single headline figure.

  A figure that is not recorded spend names its basis: `basis={:measured}`
  puts the `basis_marker/1` marker beside the label (Saved against a declared
  baseline), and `:estimated` or `:mixed` also draws the tile with a dashed
  border, because dashed means "not a recorded figure". `estimated` is
  shorthand for `basis={:estimated}`.

      <.stat label="Avoidable" estimated href={~p"/efficiency"}>
        <.money amount={@avoidable} />
      </.stat>
  """
  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :icon, :string, default: nil
  attr :tone, :atom, default: :neutral, values: [:neutral, :positive, :warning, :danger, :hero]
  # So a test can assert on the figure rather than on the label, which renders
  # whether or not any data reached the page.
  attr :id, :string, default: nil

  attr :href, :string,
    default: nil,
    doc: "where the tile drills to (`IxwayWeb.Drill.to/2`); nil renders a plain tile"

  attr :delta, :map,
    default: nil,
    doc: """
    the change against the previous period:
    `%{value: "+12%", direction: :up | :down | :flat, good: :up | :down}`.
    The sign or word is always drawn; green and red only say whether the
    direction was the good one.
    """

  attr :basis, :atom,
    default: nil,
    values: [nil, :measured, :estimated, :mixed],
    doc: "how a figure that is not paid spend was arrived at; see `basis_marker/1`"

  attr :estimated, :boolean, default: false, doc: "shorthand for `basis={:estimated}`"

  slot :info, doc: "a definition behind an (i) in the tile's corner" do
    attr :label, :string
  end

  slot :inner_block, required: true

  slot :note,
    doc: """
    a line under the hint that may carry its own links — the in-product next
    step when the figure is missing, or a drill into part of the figure. A
    link inside a link is not a link anyone can click, so on a tile that
    drills the tile's own link is stretched over the tile rather than
    wrapped around it, and the note's links sit above it.
    """

  @spec stat(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def stat(assigns) do
    assigns = assign(assigns, :basis, stat_basis(assigns))

    ~H"""
    <%!--
      One tile, two wrappers: a tile that drills is a link in its entirety —
      a count is a question and the filtered list is its answer — and the
      hover says so. `nil` is the contract for "nowhere to go" (ADR-0064), so
      a tile whose target is missing renders exactly as it always has.
    --%>
    <.link
      :if={@href && @note == [] && @info == []}
      id={@id}
      navigate={@href}
      class={["ix-stat rounded-box hover:bg-base-200/60", stat_tone(@tone), stat_basis_class(@basis)]}
    >
      <.stat_body
        label={@label}
        hint={@hint}
        icon={@icon}
        tone={@tone}
        delta={@delta}
        basis={@basis}
      >
        {render_slot(@inner_block)}
      </.stat_body>
    </.link>
    <%!--
      A drilling tile with a note: the tile's link covers the whole tile
      through its `::after`, and the note is positioned after it, so it
      paints above that cover and its own links take their clicks.
    --%>
    <div
      :if={@href && (@note != [] || @info != [])}
      class={["ix-stat rounded-box", stat_tone(@tone), stat_basis_class(@basis)]}
    >
      <.stat_info :if={@info != []} info={@info} label={@label} />
      <.link
        id={@id}
        navigate={@href}
        class="block after:absolute after:inset-0 after:rounded-box"
      >
        <.stat_body
          label={@label}
          hint={@hint}
          icon={@icon}
          tone={@tone}
          delta={@delta}
          basis={@basis}
        >
          {render_slot(@inner_block)}
        </.stat_body>
      </.link>
      <p :if={@note != []} class="relative mt-1 text-xs">{render_slot(@note)}</p>
    </div>
    <div
      :if={!@href}
      id={@id}
      class={["ix-stat rounded-box", stat_tone(@tone), stat_basis_class(@basis)]}
    >
      <.stat_info :if={@info != []} info={@info} label={@label} />
      <.stat_body
        label={@label}
        hint={@hint}
        icon={@icon}
        tone={@tone}
        delta={@delta}
        basis={@basis}
      >
        {render_slot(@inner_block)}
      </.stat_body>
      <p :if={@note != []} class="mt-1 text-xs">{render_slot(@note)}</p>
    </div>
    """
  end

  # The (i) sits in the tile's corner, outside any drilling link (a button in
  # an anchor is not a button anyone can press) and above its stretched cover.
  attr :info, :list, required: true
  attr :label, :string, required: true

  defp stat_info(assigns) do
    ~H"""
    <span class="ix-stat-info">
      <.info_popover :for={info <- @info} align={:end} label={info[:label] || "About #{@label}"}>
        {render_slot(info)}
      </.info_popover>
    </span>
    """
  end

  attr :label, :string, required: true
  attr :hint, :string, default: nil
  attr :icon, :string, default: nil
  attr :tone, :atom, required: true
  attr :delta, :map, default: nil
  attr :basis, :atom, default: nil
  slot :inner_block, required: true

  defp stat_body(assigns) do
    ~H"""
    <div class="ix-label flex items-center gap-1.5">
      <.icon :if={@icon} name={@icon} class="size-3.5" />
      <span class="truncate">{@label}</span>
      <.basis_marker :if={@basis} kind={@basis} class="badge-xs" />
    </div>
    <div class={["ix-stat-value", tone_class(@tone)]}>
      {render_slot(@inner_block)}
    </div>
    <p :if={@delta} class="ix-stat-note">
      <span class={delta_class(@delta)}>
        <span aria-hidden="true">{delta_glyph(@delta)}</span>
        {@delta.value}<span class="sr-only">{delta_word(@delta)}</span>
      </span>
    </p>
    <p :if={@hint} class="ix-stat-note truncate" title={@hint}>{@hint}</p>
    """
  end

  defp delta_glyph(%{direction: :up}), do: "▲"
  defp delta_glyph(%{direction: :down}), do: "▼"
  defp delta_glyph(_delta), do: "–"

  defp delta_word(%{direction: direction}), do: Atom.to_string(direction)

  # Colour only says whether the direction was the good one; a flat delta is
  # neither, and the sign and glyph carry the direction either way.
  defp delta_class(%{direction: :flat}), do: nil
  defp delta_class(%{direction: direction, good: direction}), do: "is-good"
  defp delta_class(_delta), do: "is-bad"

  @doc """
  The text colour a tone paints, for a figure that is not in a `stat/1`
  tile — a card's headline amount, say — so it follows the same rule.
  """
  @spec tone_class(tone :: :positive | :warning | :danger | :neutral | :hero) :: String.t() | nil
  def tone_class(:positive), do: "text-success"
  def tone_class(:warning), do: "text-warning"
  def tone_class(:danger), do: "text-error"
  def tone_class(:neutral), do: nil
  def tone_class(:hero), do: nil

  defp stat_tone(:hero), do: "ix-stat-hero"
  defp stat_tone(_tone), do: nil

  defp stat_basis(%{basis: nil, estimated: true}), do: :estimated
  defp stat_basis(%{basis: basis}), do: basis

  defp stat_basis_class(basis) when basis in [:estimated, :mixed], do: "ix-stat-est"
  defp stat_basis_class(_basis), do: nil

  @doc """
  Renders a cost, as `IxwayWeb.Metric.money/2` reads it: `$1,234.50`,
  `<$0.01`, `−$12.30`.

  A `nil` amount is **not** zero. It means we could not price the request, and
  that is a first-class state precisely because a confident `$0.00` is
  indistinguishable from a measured free request — and prices as one.

  `unit` is unit money: four decimals for the cost of one request or one turn
  and for a per-request average (`$0.0474`, smallest shown `<$0.0001`,
  measured zero `$0.0000`). Sessions, runs and every aggregate leave it off
  and read to the cent. `compact` keeps the exact amount on hover.

  ## Value states

  One form per state, decided in this order:

  | Inputs | Renders |
  |---|---|
  | `pending` | loading dots |
  | `withheld` | the word `withheld` (scope or disclosure hides the figure) |
  | `unpriced` | `UNPRICED` badge, whatever the amount |
  | amount nil, `unpriced_count` 0 or nil | `—` |
  | amount nil, `unpriced_count` > 0 | `UNPRICED` badge, linked to `unpriced_href` when given; the count is in its title |
  | amount present, `unpriced_count` > 0 | the priced subtotal and a `+N` badge, linked to `unpriced_href` when given |
  | amount present, `unpriced_count` 0 or nil | the amount (a measured zero is `$0.00`) |

  The `+N` badge's title is `unpriced_text/1`: "3 unpriced requests are not
  in this amount".

  `estimated` draws the figure inside a dashed outline: money that is an
  estimate, not a recorded amount (Avoidable, API-equivalent). The outline
  takes no space, so a table cell does not shift. It applies to an amount or
  a subtotal only; `—`, `UNPRICED` and `withheld` are never outlined. Pair it
  with `basis_marker/1` where the reader needs the word.
  """
  attr :amount, :any, default: nil
  attr :compact, :boolean, default: false
  attr :unit, :boolean, default: false, doc: "four-decimal unit money (one request or turn)"
  attr :unpriced, :boolean, default: false, doc: "nothing is priced: renders `UNPRICED`"
  attr :pending, :boolean, default: false

  attr :unpriced_count, :any,
    default: nil,
    doc: "requests left out of `amount` for want of a price: the `+N` badge"

  attr :unpriced_href, :string,
    default: nil,
    doc: "where the `+N` badge links: the excluded rows (`IxwayWeb.Drill.to/2`)"

  attr :unpriced_id, :string,
    default: nil,
    doc: "an element id for the unpriced badge, where a page or test addresses it"

  attr :withheld, :boolean, default: false, doc: "scope or disclosure hides the figure"

  attr :estimated, :boolean,
    default: false,
    doc: "an estimate, not a recorded amount: dashed outline"

  attr :class, :any, default: nil

  @spec money(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def money(assigns) do
    assigns = assign(assigns, :state, money_state(assigns))

    ~H"""
    <span
      :if={@state == :pending}
      class="loading loading-dots loading-xs align-middle text-base-content/40"
      title="This request is still running"
    ></span>
    <span
      :if={@state == :unpriced and is_nil(@unpriced_href)}
      id={@unpriced_id}
      class="badge badge-warning badge-sm font-semibold"
      title={unpriced_title(@unpriced_count)}
    >
      UNPRICED
    </span>
    <.link
      :if={@state == :unpriced and @unpriced_href}
      id={@unpriced_id}
      navigate={@unpriced_href}
      class="badge badge-warning badge-sm font-semibold"
      title={unpriced_title(@unpriced_count)}
    >
      UNPRICED
    </.link>
    <span :if={@state == :absent} class="text-base-content/30">—</span>
    <span :if={@state == :withheld} class="ix-money-withheld" title={withheld_title()}>
      withheld
    </span>
    <.metric_number
      :if={@state == :amount and !@estimated and @compact}
      value={@amount}
      kind={if @unit, do: :unit_money, else: :money}
      class={@class}
    />
    <span
      :if={@state == :amount and !@estimated and !@compact}
      class={["tabular-nums", @class]}
    >
      {Metric.money(@amount, unit: @unit)}
    </span>
    <span :if={@state == :amount and @estimated} class="ix-money-est" title={estimated_title()}>
      <.money_figure amount={@amount} compact={@compact} unit={@unit} class={@class} /><span class="sr-only"> estimated</span>
    </span>
    <span :if={@state == :subtotal} class="ix-money-sub">
      <span :if={@estimated} class="ix-money-est" title={estimated_title()}>
        <.money_figure amount={@amount} compact={@compact} unit={@unit} class={@class} /><span class="sr-only"> estimated</span>
      </span>
      <.money_figure
        :if={!@estimated}
        amount={@amount}
        compact={@compact}
        unit={@unit}
        class={@class}
      />
      <.unpriced_more count={@unpriced_count} href={@unpriced_href} id={@unpriced_id} />
    </span>
    """
  end

  defp money_state(%{pending: true}), do: :pending
  defp money_state(%{withheld: true}), do: :withheld
  defp money_state(%{unpriced: true}), do: :unpriced

  defp money_state(%{amount: nil, unpriced_count: count}),
    do: if(unpriced_some?(count), do: :unpriced, else: :absent)

  defp money_state(%{unpriced_count: count}),
    do: if(unpriced_some?(count), do: :subtotal, else: :amount)

  defp unpriced_some?(count) when is_integer(count), do: count > 0
  defp unpriced_some?(_count), do: false

  defp unpriced_title(count) do
    if unpriced_some?(count),
      do: "#{unpriced_text(count)}: usage is known, the price is not",
      else: "No pricing data for this model — the cost is unknown, not zero"
  end

  defp withheld_title, do: "Hidden by your access scope or the disclosure setting"
  defp estimated_title, do: "Estimated — not a recorded amount"

  attr :amount, :any, required: true
  attr :compact, :boolean, required: true
  attr :unit, :boolean, required: true
  attr :class, :any, default: nil

  defp money_figure(%{compact: true} = assigns) do
    ~H"""
    <.metric_number value={@amount} kind={if @unit, do: :unit_money, else: :money} class={@class} />
    """
  end

  defp money_figure(assigns) do
    ~H"""
    <span class={["tabular-nums", @class]}>
      {Metric.money(@amount, unit: @unit)}
    </span>
    """
  end

  attr :count, :integer, required: true
  attr :href, :string, default: nil
  attr :id, :string, default: nil

  defp unpriced_more(%{href: nil} = assigns) do
    ~H"""
    <span
      id={@id}
      class="badge badge-warning badge-sm ix-money-more"
      title={unpriced_text(@count)}
    >
      +{Metric.delimit(@count)}<span class="sr-only"> unpriced</span>
    </span>
    """
  end

  defp unpriced_more(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@href}
      class="badge badge-warning badge-sm ix-money-more"
      title={unpriced_text(@count)}
    >
      +{Metric.delimit(@count)}<span class="sr-only"> unpriced</span>
    </.link>
    """
  end

  @doc """
  The one wording for requests a money figure leaves out for want of a
  price: `unpriced_text(3)` → `"3 unpriced requests are not in this amount"`,
  `unpriced_text(1)` → `"1 unpriced request is not in this amount"`, digits
  grouped. The `+N` badge of `money/1` carries it as its title; prose that
  states the same fact uses it too.
  """
  @spec unpriced_text(count :: non_neg_integer()) :: String.t()
  def unpriced_text(1), do: "1 unpriced request is not in this amount"

  def unpriced_text(count) when is_integer(count) and count >= 0,
    do: "#{Metric.delimit(count)} unpriced requests are not in this amount"

  @doc """
  Which measure leads a dollar-led page's KPI row (the lead-unit rule in
  "How each measure is shown"): `:spend` while at least half the requests in
  scope are priced, `:tokens` when fewer than half are. Then the token tile
  takes the hero and Spend stays a labelled subtotal with its coverage.

  Give the requests in scope and either the priced or the unpriced count:

      lead_unit(@summary.requests, unpriced: @summary.unpriced)
      #=> :spend | :tokens

      lead_unit(1_000, priced: 500)  #=> :spend  (exactly half priced)
      lead_unit(1_000, priced: 499)  #=> :tokens

  Unknown or zero counts keep today's default and Spend leads: nothing in
  scope says nothing about coverage.
  """
  @spec lead_unit(
          requests :: non_neg_integer() | nil,
          coverage :: [priced: non_neg_integer() | nil] | [unpriced: non_neg_integer() | nil]
        ) :: :spend | :tokens
  def lead_unit(requests, [{:unpriced, unpriced}])
      when is_integer(requests) and is_integer(unpriced),
      do: lead_unit(requests, priced: max(requests - unpriced, 0))

  def lead_unit(requests, [{:priced, priced}])
      when is_integer(requests) and requests > 0 and is_integer(priced),
      do: if(priced * 2 >= requests, do: :spend, else: :tokens)

  def lead_unit(_requests, [{kind, _count}]) when kind in [:priced, :unpriced], do: :spend

  @basis_kinds [:measured, :estimated, :mixed]

  @doc """
  The basis marker: how a money figure that is not plain paid spend was
  arrived at, in a word. Put it beside a Saved, Avoidable or API-equivalent
  figure (its label, tile or column header).

  * `:measured` — computed from recorded requests against a declared
    baseline: the neutral case, drawn solid.
  * `:estimated` — modelled, not recorded: dashed edge.
  * `:mixed` — part measured, part estimated: dashed edge.

  `label` replaces the word where the basis has a name of its own
  (`"API-equivalent"`) or needs its parts (`"mixed — 1,200 measured, 300
  estimated"`); the kind still sets the drawing and the title.

      <.basis_marker kind={:estimated} />
      <.basis_marker kind={:estimated} label="API-equivalent" />
  """
  attr :kind, :atom, required: true, values: @basis_kinds
  attr :label, :string, default: nil, doc: "replaces the word; defaults to the kind"
  attr :title, :string, default: nil, doc: "replaces the hover explanation"
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  @spec basis_marker(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def basis_marker(assigns) do
    ~H"""
    <span
      id={@id}
      class={["badge badge-sm ix-basis", basis_class(@kind), @class]}
      title={@title || basis_title(@kind)}
      data-basis={@kind}
    >
      {@label || Atom.to_string(@kind)}
    </span>
    """
  end

  defp basis_class(:measured), do: "badge-success badge-soft"
  defp basis_class(:estimated), do: "badge-ghost is-estimated"
  defp basis_class(:mixed), do: "badge-warning badge-soft is-estimated"

  @doc """
  What a basis word means, in a sentence: the title of `basis_marker/1`.
  """
  @spec basis_title(kind :: :measured | :estimated | :mixed) :: String.t()
  def basis_title(:measured), do: "Measured from recorded requests — not an estimate"
  def basis_title(:estimated), do: "Estimated — not a recorded amount"
  def basis_title(:mixed), do: "Part measured, part estimated — not wholly a recorded amount"

  @doc """
  The parts of a spend total that no price declared (ADR-0300,
  `Ixway.Observe.CostParts`), worded the same on every surface: the
  estimated amount the total includes, and how many requests it counts at
  $0.00 by pricing policy. `nil` when the total has neither, so a caller
  renders nothing.

  `counters` is any map carrying the `CostParts` counters: a rollup read, a
  folded slice, a total row.
  """
  @spec cost_parts_text(counters :: map() | nil) :: String.t() | nil
  def cost_parts_text(nil), do: nil

  def cost_parts_text(counters) do
    %{estimated_usd: estimated, policy_zero: zero} = CostParts.labels(counters)

    [
      estimated && "incl. #{Metric.money(estimated)} estimated, not billed",
      zero > 0 && "#{Metric.display(zero, :count).text} at $0.00 by pricing policy"
    ]
    |> Enum.filter(&is_binary/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  @doc """
  `cost_parts_text/1` as a caption under or beside an amount. Renders
  nothing when the total has no undeclared part.
  """
  attr :counters, :map, default: nil
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  @spec cost_parts(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def cost_parts(assigns) do
    assigns = assign(assigns, :text, cost_parts_text(assigns.counters))

    ~H"""
    <span
      :if={@text}
      id={@id}
      class={["text-xs text-base-content/60", @class]}
      title={"#{@text}. Priced by the pricing policy, not a declared price: an estimate is never an invoice"}
    >
      {@text}
    </span>
    """
  end

  @doc """
  Legacy: `IxwayWeb.Metric.usd/1`, a USD amount to the cent **without** the
  dollar sign, for callers that still prepend their own `$`.

  Digits group for the same reason `token_count/1`'s do: `2383.81` and
  `23838.10` are one glance apart until a comma separates them. An amount
  under half a cent renders as the bound `<0.01`, and a measured zero still
  renders `0.00`.

  A caller that prepends `$` renders `$<0.01` and `$-12.30`, which the money
  rule writes `<$0.01` and `−$12.30`. New code uses `money/1` or
  `IxwayWeb.Metric.money/2`, which carry their own `$`.
  """
  @spec format_usd(amount :: Decimal.t() | number() | String.t()) :: String.t()
  def format_usd(amount), do: Metric.usd(amount)

  @doc """
  A token count, where absence, zero and *not yet* are three different facts.

  A measured zero is already kept apart from an unknown. A request still
  running is a third state and it is not the same as either: the number does
  not exist yet, and it is coming. An em dash would say the provider never
  reported one, and a `0` would be a measurement nobody took.
  """
  attr :count, :any, default: nil
  attr :compact, :boolean, default: false
  attr :pending, :boolean, default: false
  attr :class, :any, default: nil

  @spec token_count(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def token_count(assigns) do
    ~H"""
    <span
      :if={@pending}
      class="loading loading-dots loading-xs align-middle text-base-content/40"
      title="This request is still running"
    ></span>
    <span :if={!@pending and is_nil(@count)} class="text-base-content/30" title="Not reported">
      —
    </span>
    <.metric_number :if={@compact and !@pending and not is_nil(@count)} value={@count} class={@class} />
    <span :if={!@compact and !@pending and not is_nil(@count)} class={["tabular-nums", @class]}>
      {delimit(@count)}
    </span>
    """
  end

  @doc "A compact headline value with its unrounded value on hover and keyboard focus."
  attr :value, :any, default: nil
  attr :kind, :atom, default: :count, values: [:count, :money, :unit_money]
  attr :class, :any, default: nil

  @spec metric_number(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def metric_number(assigns) do
    assigns = assign(assigns, :display, Metric.display(assigns.value, assigns.kind))

    ~H"""
    <span
      class={["tabular-nums cursor-help", @class]}
      data-tip={@display.exact}
    >
      <span tabindex="0" aria-label={@display.exact}>{@display.text}</span>
    </span>
    """
  end

  @doc """
  Groups digits so a six-figure token count is readable at a glance:
  `IxwayWeb.Metric.delimit/1`. A float or `Decimal` count is rounded to a
  whole number first (`1234567.0` reads `1,234,567`); `nil` is an em dash.
  """
  @spec delimit(count :: integer() | float() | Decimal.t() | String.t() | nil) :: String.t()
  defdelegate delimit(count), to: Metric

  @doc """
  A 0-to-1 fraction as a percentage, to one decimal place.

  One reading for every share, rate and coverage figure on the dashboard, so
  the same quantity never renders at two precisions on two pages. Absence is
  an em dash, never `0.0%` — "nothing was measured" and "measured zero" are
  different facts.
  """
  @spec percent(value :: number() | Decimal.t() | nil) :: String.t()
  def percent(nil), do: "—"

  def percent(value) when is_float(value),
    do: :erlang.float_to_binary(value * 100, decimals: 1) <> "%"

  def percent(value) when is_integer(value), do: percent(value / 1)

  def percent(%Decimal{} = value),
    do:
      value
      |> Decimal.mult(100)
      |> Decimal.round(1)
      |> Decimal.to_string(:normal)
      |> Kernel.<>("%")

  @doc """
  `part` of `whole` as a percentage, to one decimal place.

  A whole of zero or absent is an em dash rather than a division: no share
  exists to report, which is not the same as a share of nothing.
  """
  @spec percent_of(part :: number() | Decimal.t() | nil, whole :: number() | Decimal.t() | nil) ::
          String.t()
  def percent_of(nil, _whole), do: "—"
  def percent_of(_part, nil), do: "—"

  def percent_of(_part, whole) when whole == 0, do: "—"
  def percent_of(part, whole) when is_number(part) and is_number(whole), do: percent(part / whole)

  # Aggregates may be Decimal even when the other counter is an integer.
  # Divide in Decimal before converting the ratio for display.
  def percent_of(part, whole) do
    {:ok, part} = Decimal.cast(part)
    {:ok, whole} = Decimal.cast(whole)

    if Decimal.equal?(whole, 0),
      do: "—",
      else: percent(Decimal.to_float(Decimal.div(part, whole)))
  end

  @doc """
  The token tile: one `stat/1` reading `in → out`, each side compact with
  its exact count on hover, and the cache-read share of input as its hint
  (`"62.4% cache read"`).

  `input` is **total** input — uncached input plus cache reads and cache
  writes (`Ixway.Pricing.total_input/1`) — so the share is of everything
  the model read. An unknown side is `—`, never `0`; with both unknown the
  figure is a single `—`. The hint is left off when no share exists (cache
  read or input unknown, or input zero); a measured zero reads `0.0% cache
  read`.

      <.token_tile id="tokens" input={@input} output={@output} cache_read={@cache_read}>
        <:info>Requests with no reported usage are not counted.</:info>
      </.token_tile>
  """
  attr :input, :any, required: true, doc: "total input tokens; integer, Decimal or nil"
  attr :output, :any, required: true, doc: "output tokens; integer, Decimal or nil"
  attr :cache_read, :any, default: nil, doc: "cache-read tokens, part of `input`; for the hint"
  attr :label, :string, default: "Tokens"
  attr :id, :string, default: nil
  attr :icon, :string, default: nil
  attr :tone, :atom, default: :neutral, values: [:neutral, :positive, :warning, :danger, :hero]
  attr :href, :string, default: nil, doc: "where the tile drills to; nil renders a plain tile"

  slot :info, doc: "a definition behind an (i) in the tile's corner" do
    attr :label, :string
  end

  @spec token_tile(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def token_tile(assigns) do
    assigns = assign(assigns, :hint, cache_read_hint(assigns.cache_read, assigns.input))

    ~H"""
    <.stat
      label={@label}
      id={@id}
      icon={@icon}
      tone={@tone}
      href={@href}
      hint={@hint}
    >
      <:info :for={info <- @info} label={info[:label]}>{render_slot(info)}</:info>
      <span :if={is_nil(@input) and is_nil(@output)} class="text-base-content/30" title="Not reported">
        —
      </span>
      <span :if={not (is_nil(@input) and is_nil(@output))} class="text-lg">
        <.token_count count={@input} compact />
        <span class="text-base-content/40">→</span>
        <.token_count count={@output} compact />
      </span>
    </.stat>
    """
  end

  defp cache_read_hint(cache_read, input) do
    case percent_of(cache_read, input) do
      "—" -> nil
      share -> share <> " cache read"
    end
  end

  # Fixed order and fixed colour: a tier wears the same hue on every page, so
  # the four were checked for colour-vision separation in both themes.
  @tiers [
    {:uncached_input, "Uncached input", "message"},
    {:cache_read, "Cache read", "block"},
    {:cache_write, "Cache write", "agent"},
    {:output, "Output", "turn"}
  ]

  @doc """
  One token total split into its billing tiers: uncached input, cache read,
  cache write and output, always in that order and in those colours.

  A nil tier was not reported, which is not zero: it draws no segment and the
  accessible name says so. With every tier nil there is nothing to draw and
  the component reads `—`. A measured zero draws no segment either, and keeps
  its `0` in the legend and the accessible name.

  `size={:compact}` is the bar alone, for a table cell; the default adds the
  legend. Shares are of the reported tiers' sum. A tier count may be an
  integer, a float or a `Decimal` (a database sum); it is rounded to whole
  tokens.

  `heading` puts a line above the bar naming what it splits (a backend, a
  model) with the reported tiers' sum on the right, compact with the exact
  value on hover: one bar per row in a panel. A table row already names its
  subject, so a table cell leaves it off.

      <.tier_bar
        id="session-tiers-bar"
        uncached_input={@fresh}
        cache_read={@read}
        cache_write={@write}
        output={@output}
      />

      <.tier_bar :for={b <- @backends} id={"tiers-\#{b.id}"} heading={b.name} size={:compact} ... />
  """
  attr :id, :string, required: true

  attr :uncached_input, :any,
    default: nil,
    doc: "input neither read from nor written to cache; integer, float, Decimal or nil"

  attr :cache_read, :any, default: nil, doc: "integer, float, Decimal or nil"
  attr :cache_write, :any, default: nil, doc: "integer, float, Decimal or nil"
  attr :output, :any, default: nil, doc: "integer, float, Decimal or nil"
  attr :size, :atom, default: :regular, values: [:regular, :compact]

  attr :label, :string,
    default: "Token tiers",
    doc: "what the bar measures, for its accessible name"

  attr :heading, :string,
    default: nil,
    doc: "a visible name above the bar, with the reported tiers' sum beside it"

  attr :class, :any, default: nil

  @spec tier_bar(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def tier_bar(assigns) do
    counts = for {key, _label, _hue} <- @tiers, do: tier_count(assigns[key])
    total = counts |> Enum.reject(&is_nil/1) |> Enum.sum()

    tiers =
      for {{key, label, hue}, tokens} <- Enum.zip(@tiers, counts) do
        %{key: key, label: label, hue: hue, tokens: tokens, text: tier_text(label, tokens, total)}
      end

    assigns =
      assign(assigns,
        tiers: tiers,
        total: total,
        partial?: Enum.any?(counts, &is_nil/1),
        reported?: Enum.any?(counts, &(not is_nil(&1))),
        summary: Enum.map_join(tiers, ", ", &tier_phrase(&1, total))
      )

    ~H"""
    <div :if={@heading && !@reported?} id={@id} class={["ix-tier", @class]}>
      <div class="ix-tier-head">
        <span class="truncate" title={@heading}>{@heading}</span>
        <span class="text-base-content/30" title="Not reported">—</span>
      </div>
    </div>
    <span
      :if={!@heading && !@reported?}
      id={@id}
      class={["text-base-content/30", @class]}
      title="Not reported"
    >
      —
    </span>
    <div
      :if={@reported?}
      id={@id}
      class={["ix-tier", @size == :compact && "is-compact", @total == 0 && "is-empty", @class]}
    >
      <div :if={@heading} class="ix-tier-head">
        <span class="truncate" title={@heading}>{@heading}</span>
        <span
          class="ix-tier-total"
          title={if @partial?, do: "Sum of the reported tiers only", else: "Sum of the four tiers"}
        >
          <.metric_number value={@total} class="text-base-content" />
        </span>
      </div>
      <div class="ix-tier-bar" role="img" aria-label={"#{@label}: #{@summary}"}>
        <i
          :for={tier <- @tiers}
          :if={tier.tokens not in [nil, 0]}
          class="ix-tier-seg"
          data-tier={tier.key}
          style={"--c: var(--flame-#{tier.hue}-line); flex-grow: #{tier.tokens}"}
          title={tier.text}
        ></i>
      </div>
      <div :if={@size == :regular} class="ix-legend ix-tier-key">
        <span :for={tier <- @tiers} data-tier-key={tier.key} title={tier.text}>
          <i style={"--c: var(--flame-#{tier.hue}-line)"}></i>{tier.label}
          <.metric_number :if={tier.tokens} value={tier.tokens} class="text-base-content" />
          <span :if={is_nil(tier.tokens)}>—</span>
        </span>
      </div>
    </div>
    """
  end

  defp tier_count(nil), do: nil
  defp tier_count(tokens) when is_integer(tokens), do: max(tokens, 0)
  defp tier_count(tokens) when is_float(tokens), do: tokens |> round() |> tier_count()

  defp tier_count(%Decimal{} = tokens),
    do: tokens |> Decimal.round(0, :half_up) |> Decimal.to_integer() |> tier_count()

  # The hover line: label · exact count · share of the reported tiers.
  defp tier_text(label, nil, _total), do: "#{label} · not reported"

  defp tier_text(label, tokens, total),
    do: "#{label} · #{delimit(tokens)} · #{percent_of(tokens, total)}"

  defp tier_phrase(%{label: label, tokens: nil}, _total), do: "#{label} not reported"

  defp tier_phrase(%{label: label, tokens: tokens}, total),
    do: "#{label} #{delimit(tokens)} (#{percent_of(tokens, total)})"
end
