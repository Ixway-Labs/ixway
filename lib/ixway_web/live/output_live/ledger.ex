defmodule IxwayWeb.OutputLive.Ledger do
  @moduledoc """
  The work-product ledger, as the label sees it: what the tokens bought,
  counted by kind with one server-paged page of the rows behind the counts.

  It moved here from the Insights page (UI restructure, ADR-0212), and it
  keeps the behaviour that fixed the "drilldowns don't work" report:

    * the kind chips are links, and the active one says so and clears;
    * rows with no turn are held back behind a count (`unanchored`), and
      shown on request, because there is no session to open from them;
    * a title that links reads as a link, and an unanchored product that
      has a durable output still opens that output;
    * the output link goes through `IxwayWeb.Drill`.

  The page owns the reads, the URL and the pager; this module renders what
  it is handed. Titles and the labeler's sentence are prose, so on a named
  person's rows they are under the gate (ADR-0066).
  """

  use IxwayWeb, :html

  alias Ixway.Org.Gate
  alias IxwayWeb.{Drill, TimeText}

  attr :ledger, :map, required: true, doc: "`Ixway.Observe.Extract.Insights.product_ledger/1`"

  attr :product_view, :map,
    required: true,
    doc: "%{kind, unanchored?} — the ledger's own URL view"

  attr :expanded, :any, required: true, doc: "a MapSet of the product ids a reader opened"
  attr :products_page, :map, required: true, doc: "`Pagination.meta/2` for the ledger"

  attr :path, :any,
    required: true,
    doc: "fn changes -> href, the page's URL with the ledger's params set"

  attr :ctx, :map,
    required: true,
    doc: "the page's drill context: window, origin and the entities the reader may open"

  attr :gate, Gate, required: true
  attr :named?, :boolean, default: false

  @spec ledger(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def ledger(assigns) do
    assigns = assign(assigns, :products, assigns.ledger.recent)

    ~H"""
    <div
      :if={@ledger.counts == []}
      id="product-ledger-empty"
      class="px-4 py-6 text-sm text-base-content/60"
    >
      No work products yet; they appear once labeled traffic produces some.
    </div>

    <%!--
      Rows with no turn have no session to open, so they are held back
      until asked for. The count and the way to show them stay in view
      even when nothing else is listed.
    --%>
    <div
      :if={@ledger.unanchored > 0 or @product_view.unanchored?}
      id="product-unanchored-control"
      class="px-4 pt-3 text-xs text-base-content/60"
    >
      <span class="tabular-nums">{delimit(@ledger.unanchored)}</span>
      <span :if={!@product_view.unanchored?}>
        unanchored hidden ·
        <.link
          id="product-unanchored-show"
          patch={@path.(%{"unanchored" => "1"})}
          class="link link-primary"
        >
          show
        </.link>
      </span>
      <span :if={@product_view.unanchored?}>
        unanchored shown ·
        <.link
          id="product-unanchored-hide"
          patch={@path.(%{"unanchored" => nil})}
          class="link link-primary"
        >
          hide
        </.link>
      </span>
    </div>

    <div :if={@ledger.counts != []} class="space-y-4">
      <div id="product-ledger" class="flex flex-wrap items-center gap-2 px-4 pt-4">
        <.link
          :for={row <- @ledger.counts}
          id={"product-kind-#{row.kind}"}
          patch={@path.(%{"product_kind" => row.kind})}
          aria-current={@product_view.kind == row.kind && "true"}
          class={[
            "badge badge-lg gap-1",
            if(@product_view.kind == row.kind, do: "badge-primary", else: "badge-ghost")
          ]}
        >
          <.term axis={:work_product_kind} value={row.kind} class="font-medium" />
          <span class="tabular-nums">{delimit(row.count)}</span>
        </.link>
        <span
          :if={@product_view.kind}
          id="product-kind-active"
          class="text-xs text-base-content/60"
        >
          Showing <.term axis={:work_product_kind} value={@product_view.kind} /> only ·
          <.link
            id="product-kind-clear"
            patch={@path.(%{"product_kind" => nil})}
            class="link link-primary"
          >
            clear
          </.link>
        </span>
      </div>

      <div class="overflow-x-auto">
        <%!-- sort: none — server-paged in recency order --%>
        <table id="product-recent" data-pagination="server" class="table table-sm">
          <thead>
            <tr>
              <th>Kind</th>
              <th>Title</th>
              <th>Evidence</th>
              <th>Repository</th>
              <th>Link</th>
              <th>Source</th>
              <th>Session</th>
            </tr>
          </thead>
          <%!--
            Two affordances, kept apart: the chevron expands the detail
            row in place, the title opens the producing turn. A whole-row
            click would have to be one or the other, and it used to be
            the expand — which left the eight-character chip as the only
            way to the work itself.
          --%>
          <tbody :for={product <- @products}>
            <tr id={"product-#{product.id}"} class="hover:bg-base-200/60">
              <td>
                <span class="flex items-center gap-1.5">
                  <button
                    type="button"
                    id={"product-#{product.id}-toggle"}
                    phx-click="toggle_product"
                    phx-value-id={product.id}
                    aria-expanded={to_string(MapSet.member?(@expanded, product.id))}
                    aria-label="Show detail"
                    class="cursor-pointer rounded p-0.5 hover:bg-base-300"
                  >
                    <.icon
                      name={
                        if MapSet.member?(@expanded, product.id),
                          do: "hero-chevron-down",
                          else: "hero-chevron-right"
                      }
                      class="size-3 shrink-0 text-base-content/40"
                    />
                  </button>
                  <.term
                    axis={:work_product_kind}
                    value={product.kind}
                    class="badge badge-ghost badge-sm"
                  />
                </span>
              </td>
              <td class="max-w-md truncate">
                <.link
                  :if={product_href(product, @ctx)}
                  data-row-link
                  navigate={product_href(product, @ctx)}
                  class="link link-primary"
                >
                  {title_of(product, @gate, @named?) || "untitled"}
                </.link>
                <span :if={!product_href(product, @ctx) and title_of(product, @gate, @named?)}>{title_of(
                  product,
                  @gate,
                  @named?
                )}</span>
                <span
                  :if={!product_href(product, @ctx) and is_nil(title_of(product, @gate, @named?))}
                  class="text-base-content/60"
                >
                  untitled
                </span>
              </td>
              <%!--
                The refs the detector recorded, rendered as evidence. The
                link, where there is one, is the durable output's (next
                two columns) — a sha links only through a resolved
                repository, never a guessed URL.
              --%>
              <td class="text-xs">
                <% items = evidence_items(product.refs) %>
                <span :if={items == []} class="text-base-content/30">—</span>
                <span :if={items != []} class="flex flex-wrap items-center gap-1">
                  <%= for item <- items do %>
                    <code
                      :if={match?({:chip, _text, _title}, item)}
                      title={elem(item, 2)}
                      class="inline-block max-w-56 truncate rounded bg-base-200 px-1 py-0.5 align-bottom font-mono text-xs text-base-content"
                    >{elem(item, 1)}</code>
                    <span :if={match?({:text, _text}, item)} class="text-base-content/60">
                      {elem(item, 1)}
                    </span>
                    <span :if={match?({:more, _count}, item)} class="text-base-content/60">
                      +{elem(item, 1)} more
                    </span>
                  <% end %>
                </span>
              </td>
              <%!--
                The durable output behind the product (ADR-0067): its
                repository, its link out (external only for an http(s)
                locator — a path never links), and how the locator was
                read. A product with no output — an aggregate, or a plane
                not yet backfilled — shows a dash, not a guess.
              --%>
              <td class="text-xs">
                <span
                  :if={product.output && product.output.repository}
                  id={"product-#{product.id}-repository"}
                  class="font-mono text-xs"
                >
                  {product.output.repository}
                </span>
                <span
                  :if={!(product.output && product.output.repository)}
                  class="text-base-content/30"
                >
                  —
                </span>
              </td>
              <td class="text-xs">
                <span :if={product.output} class="flex items-center gap-1.5">
                  <.link
                    :if={output_href(product.output, @ctx)}
                    id={"product-#{product.id}-output"}
                    navigate={output_href(product.output, @ctx)}
                    title="Open the output"
                    class="link link-hover max-w-40 truncate rounded bg-base-200 px-1 py-0.5 font-mono text-xs"
                  >
                    {product.output.locator ||
                      "output #{String.slice(product.output.id, 0, 8)}"}
                  </.link>
                  <span
                    :if={is_nil(output_href(product.output, @ctx))}
                    id={"product-#{product.id}-output"}
                    class="max-w-40 truncate rounded bg-base-200 px-1 py-0.5 font-mono text-xs"
                  >
                    {product.output.locator ||
                      "output #{String.slice(product.output.id, 0, 8)}"}
                  </span>
                  <a
                    :if={product.output.href}
                    id={"product-#{product.id}-link"}
                    href={product.output.href}
                    target="_blank"
                    rel="noopener"
                    title="Open outside ixway"
                    class="link link-hover inline-flex items-center"
                  >
                    <.icon name="hero-arrow-top-right-on-square" class="size-3" />
                  </a>
                  <.confidence_badge
                    id={"product-#{product.id}-confidence"}
                    confidence={product.output.confidence}
                    title="Locator confidence: exact from the producer's own result, inferred from the input or a neighbouring line"
                  />
                </span>
                <span :if={is_nil(product.output)} class="text-base-content/30">—</span>
              </td>
              <td class="text-xs text-base-content/60">{product.source}</td>
              <%!--
                A product with no turn has no session to show — the
                session is reached through the turn — and says why: the
                row is a fact the labeler will re-anchor, not a gap.
              --%>
              <td class="text-xs">
                <.short_id
                  :if={product.session_id}
                  value={product.session_id}
                  length={8}
                  href={product_href(product, @ctx)}
                />
                <span
                  :if={is_nil(product.session_id)}
                  id={"product-#{product.id}-unanchored"}
                  class="text-base-content/60"
                  title="Reingest nilified this product's turn; the next labeling pass over the session re-attaches it"
                >
                  unanchored — turn re-attached on next labeling pass
                </span>
              </td>
            </tr>

            <%!--
              The detail row. `detail` is the labeler's sentence about the
              product and was stored but never rendered; the full `refs`
              map is the detector's evidence, shown whole here rather than
              capped at three chips as the summary column does.
            --%>
            <tr
              :if={MapSet.member?(@expanded, product.id)}
              id={"product-detail-#{product.id}"}
              class="bg-base-200/40"
            >
              <td colspan="7" class="text-sm">
                <div class="space-y-2 px-2 py-1">
                  <p :if={detail_of(product, @gate, @named?)} class="text-base-content/80">
                    {detail_of(product, @gate, @named?)}
                  </p>
                  <p
                    :if={is_nil(detail_of(product, @gate, @named?))}
                    class="text-xs italic text-base-content/60"
                  >
                    The labeler recorded no detail for this product — its existence is the
                    detector's, and only the title is the labeler's.
                  </p>

                  <dl
                    :if={product.refs not in [nil, %{}]}
                    class="grid gap-1 text-xs sm:grid-cols-[8rem_1fr]"
                  >
                    <%= for {key, value} <- Enum.sort_by(product.refs, &elem(&1, 0)) do %>
                      <dt class="font-medium text-base-content/60">{key}</dt>
                      <dd class="min-w-0 break-all font-mono text-base-content/80">
                        {ref_value(value)}
                      </dd>
                    <% end %>
                  </dl>

                  <p class="text-xs text-base-content/60">
                    <span class="font-medium">{product.source}</span>
                    <span :if={product.source in ~w(deterministic confirmed)}>
                      — a detector proved this one exists
                    </span>
                    <span :if={product.source == "llm"}>
                      — the labeler alone saw this; no detector proved it
                    </span>
                    · recorded {TimeText.display(product.inserted_at, :second)}
                  </p>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.pager meta={@products_page} table="products" />
    </div>
    """
  end

  # The product opens on the producing turn's own row of its session's
  # timeline. A product whose turn reingest nilified has no session either,
  # so it gets `nil` and the row says so in words rather than with a dash.
  defp product_href(%{session_id: session_id, turn_id: turn_id}, ctx)
       when is_binary(session_id) and is_binary(turn_id),
       do: Drill.to({:session, session_id, turn: turn_id}, ctx)

  # An unanchored product still has its output's own page, when it has one.
  defp product_href(%{output: %{id: _} = output}, ctx), do: output_href(output, ctx)
  defp product_href(_product, _ctx), do: nil

  defp output_href(%{id: id}, ctx), do: Drill.to({:output, id}, ctx)

  # A title and a detail are prose: on a named person's rows, the gate's.
  defp title_of(product, gate, true), do: Gate.prose(gate, product.title)
  defp title_of(product, _gate, false), do: product.title
  defp detail_of(product, gate, true), do: Gate.prose(gate, product.detail)
  defp detail_of(product, _gate, false), do: product.detail

  # `refs` is an open map (the detectors' evidence: shas, commands, paths);
  # this renders what exists rather than guessing keys, and never dumps the
  # raw map. Chips for the values that read as artifacts, `key: value` text
  # for the rest, keys sorted so a row renders stably.
  @evidence_chip_keys ~w(command path)
  @evidence_list_shown 3
  @sha_short 7

  defp evidence_items(refs) when refs == %{} or is_nil(refs), do: []

  defp evidence_items(refs) do
    refs
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.flat_map(&evidence_item/1)
  end

  defp evidence_item({"sha", sha}) when is_binary(sha),
    do: [{:chip, String.slice(sha, 0, @sha_short), sha}]

  defp evidence_item({key, value}) when key in @evidence_chip_keys and is_binary(value),
    do: [{:chip, value, value}]

  defp evidence_item({_key, values}) when is_list(values) do
    {shown, rest} = Enum.split(values, @evidence_list_shown)
    chips = for value <- shown, do: {:chip, to_string(value), to_string(value)}

    case rest do
      [] -> chips
      _elided -> chips ++ [{:more, length(rest)}]
    end
  end

  defp evidence_item({key, value}) when is_binary(value) or is_number(value) or is_boolean(value),
    do: [{:text, "#{key}: #{value}"}]

  # An evidence value this view has no rendering for: name the key rather
  # than dump the value.
  defp evidence_item({key, _value}), do: [{:text, key}]

  # A ref value rendered for the detail row: lists join, scalars print, and
  # anything else names its shape rather than dumping a struct.
  defp ref_value(value) when is_list(value), do: Enum.map_join(value, ", ", &to_string/1)
  defp ref_value(value) when is_binary(value), do: value
  defp ref_value(value) when is_number(value) or is_boolean(value), do: to_string(value)

  defp ref_value(value) when is_map(value),
    do: Enum.map_join(value, ", ", fn {k, v} -> "#{k}: #{v}" end)

  defp ref_value(_value), do: "—"
end
