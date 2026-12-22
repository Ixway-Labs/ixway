defmodule IxwayWeb.Pagination do
  @moduledoc """
  Page state, the slice it selects, and the control that drives it.

  ## Sorting spans the corpus, and that is structural rather than careful

  The failure this module is shaped to prevent is a table where "sort by cost,
  descending" quietly means "the most expensive of the twenty-five you happen
  to be looking at". It is easy to write by accident, because the rows on
  screen are the ones nearest to hand, and it is nearly impossible to *notice*:
  every page looks correctly sorted.

  So `page/4` takes the sort and the whole row set and does both steps itself,
  in that order. A caller cannot slice first, because a caller never slices at
  all. The pages a reader walks through are windows onto one ordering of
  everything, and `page/2` exists for the tables that carry no sort of their
  own rather than as an invitation to pre-slice.

  ## The threshold, and why the control disappears

  `paged?` is true when the corpus exceeds the **smallest size that table
  offers**, because below that every page size shows the same thing and the
  control is a row of furniture that answers nothing. It deliberately keys on
  the *corpus* rather than the chosen size: a reader who has selected "All"
  still needs the control that got them there.

  The smallest offered size rather than a fixed number, because tables do not
  all open at the same height — the panels under a session's graphs open at ten
  — and a threshold of twenty-five would let one of those hide five rows of a
  fifteen-row corpus with no pager to reveal them.

  This matters at both ends of the range this project aims at. A homelab with
  nine virtual keys never sees a pager; an enterprise with nine hundred gets
  one on the same table with no configuration.

  ## Clamping, because these tables move

  Nearly every table here folds live traffic or re-queries under a filter, so
  the corpus can shrink while someone is reading page nine of it. `page/4`
  clamps to the last page that exists and reports the page it actually used, so
  the reader lands on rows instead of on an empty table with no way back.
  """

  use Phoenix.Component

  import IxwayWeb.CoreComponents, only: [icon: 1]

  @default_per_page 25

  # `:all` is a real option rather than a large number: someone exporting a
  # table or hunting with the browser's own find needs every row present, and a
  # "999999" that is really a cap is a lie the moment a corpus exceeds it.
  @options [25, 50, 100, :all]

  @type per_page :: pos_integer() | :all
  @type t :: %{page: pos_integer(), per_page: per_page(), options: [per_page()]}
  @type meta :: %{
          page: pos_integer(),
          per_page: per_page(),
          options: [per_page()],
          total: non_neg_integer(),
          pages: pos_integer(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          paged?: boolean()
        }

  @doc """
  The state a table starts in: the first page, at the size it opens on.

  The **option list lives in the state** rather than being passed at each call.
  Every question about page size is a question about what this table offers —
  which sizes are legal to resize to, which to draw in the menu, and what the
  smallest one is (see `paged?` in the moduledoc) — and a set of sizes that
  travelled separately from the state would eventually disagree with it.

  Three tables pass their own. The two panels under a session's graphs open
  at ten, because they sit beneath a graph and a taller default pushes it off
  screen. The requests ledger omits "All", which `Ledger.recent/1`'s 500-row
  cap cannot honour: an option that quietly means "the first five hundred of
  forty thousand" is worse than not offering it.
  """
  @spec new(per_page :: per_page(), options :: [per_page()]) :: t()
  def new(per_page \\ @default_per_page, options \\ @options) do
    %{page: 1, per_page: per_page, options: options}
  end

  @doc """
  Sorts the whole corpus, then returns the requested page of it.

  Both steps, in one call, on purpose — see the moduledoc. `keyer` and the
  `{field, direction}` sort are exactly what `DashboardComponents.sort_rows/3`
  takes, so a table gains pagination without restating how it sorts.
  """
  @spec page(
          rows :: [row],
          sort :: {atom(), :asc | :desc},
          keyer :: (row, atom() -> term()),
          state :: t()
        ) :: {[row], meta()}
        when row: term()
  def page(rows, sort, keyer, state) do
    rows
    |> IxwayWeb.DashboardComponents.sort_rows(sort, keyer)
    |> page(state)
  end

  @doc """
  Returns a page of rows in the order they were given.

  For tables whose order is fixed — a ledger read back newest-first by the
  query, a capability list in configuration order — where there is no sort for
  `page/4` to apply.
  """
  @spec page(rows :: [row], state :: t()) :: {[row], meta()} when row: term()
  def page(rows, state) do
    total = length(rows)
    meta = build_meta(total, state)

    {slice(rows, meta), meta}
  end

  defp slice(rows, %{per_page: :all}), do: rows
  defp slice(_rows, %{total: 0}), do: []
  defp slice(rows, meta), do: Enum.slice(rows, meta.from - 1, meta.per_page)

  @doc """
  The pager's numbers for a corpus the page never holds in full.

  A table backed by `LIMIT`/`OFFSET` knows its total from a count query and its
  rows from a different one, so there is no list to measure. `offset/1` turns
  the result back into the query it describes.
  """
  @spec meta(total :: non_neg_integer(), state :: t()) :: meta()
  def meta(total, %{page: _page, per_page: _per_page} = state) do
    build_meta(total, state)
  end

  @doc "The SQL offset a page starts at."
  @spec offset(meta :: meta()) :: non_neg_integer()
  def offset(%{from: 0}), do: 0
  def offset(%{from: from}), do: from - 1

  defp build_meta(total, %{page: page, per_page: per_page, options: options}) do
    pages = page_count(total, per_page)
    # The corpus can have shrunk since the reader last clicked; land them on
    # rows rather than past the end.
    page = min(page, pages)

    %{
      page: page,
      per_page: per_page,
      options: options,
      total: total,
      pages: pages,
      from: first_row(total, page, per_page),
      to: last_row(total, page, per_page),
      paged?: total > smallest(options)
    }
  end

  # The smallest size this table offers, which is what decides whether it gets a
  # pager at all.
  #
  # Not the *current* size: a reader who has selected "All", or 100, still needs
  # the control that got them there. And not a module-wide constant either — a
  # table that opens at ten rows hides five of a fifteen-row corpus if the
  # pager only appears past twenty-five, which is exactly the silent truncation
  # this module exists to remove. Because this is the minimum, `pages > 1`
  # always implies `paged?`.
  defp smallest(options) do
    case Enum.reject(options, &(&1 == :all)) do
      [] -> @default_per_page
      sizes -> Enum.min(sizes)
    end
  end

  defp page_count(_total, :all), do: 1
  defp page_count(0, _per_page), do: 1
  defp page_count(total, per_page), do: ceil(total / per_page)

  # "1–0 of 0" is arithmetic, not a sentence. An empty corpus has no range.
  defp first_row(0, _page, _per_page), do: 0
  defp first_row(_total, _page, :all), do: 1
  defp first_row(_total, page, per_page), do: (page - 1) * per_page + 1

  defp last_row(0, _page, _per_page), do: 0
  defp last_row(total, _page, :all), do: total
  defp last_row(total, page, per_page), do: min(page * per_page, total)

  @doc """
  Moves to a page, given the value a click sends.

  A page below one is refused rather than clamped up, because the only ways to
  produce one are a hand-edited event and a bug — and silently treating either
  as "page 1" hides both.
  """
  @spec to_page(state :: t(), page :: pos_integer() | String.t()) :: t()
  def to_page(state, page) when is_integer(page) and page >= 1, do: %{state | page: page}

  def to_page(state, page) when is_binary(page) do
    case Integer.parse(page) do
      {number, ""} when number >= 1 -> %{state | page: number}
      _other -> state
    end
  end

  def to_page(state, _page), do: state

  @doc """
  The page holding the first row `fun` accepts, at the size the reader chose
  — or the page as it was, when no row does.

  What a deep link into a paged table needs: a fragment never reaches the
  server, so a link to a row on any page but the first was a dead scroll
  until the server could page to it.
  """
  @spec page_of(rows :: [row], state :: t(), fun :: (row -> boolean())) :: t()
        when row: term()
  def page_of(_rows, %{per_page: :all} = state, _fun), do: state

  def page_of(rows, %{per_page: per_page} = state, fun) do
    case Enum.find_index(rows, fun) do
      nil -> state
      index -> %{state | page: div(index, per_page) + 1}
    end
  end

  @doc """
  Changes the page size, keeping the reader near the rows they were reading.

  Snapping to page 1 on every resize throws away the reader's place, which is
  usually the reason they reached for a bigger page in the first place. The
  first row currently visible stays visible; the page number moves to wherever
  that row now lives.

  A size nobody offered is not a new page size: the value arrives from a form
  post, so anything is reachable by hand. It is checked against the set the
  *table* carries, so a query-backed table that cannot honour "All" cannot be
  handed it either.
  """
  @spec resize(state :: t(), per_page :: String.t() | per_page()) :: t()
  def resize(state, per_page) when is_binary(per_page) do
    case parse_size(per_page) do
      {:ok, size} -> resize(state, size)
      :error -> state
    end
  end

  def resize(%{options: options} = state, :all) do
    if :all in options, do: %{state | per_page: :all, page: 1}, else: state
  end

  def resize(%{options: options} = state, per_page) when is_integer(per_page) do
    if per_page in options do
      first = first_visible(state)

      %{state | per_page: per_page, page: div(first - 1, per_page) + 1}
    else
      state
    end
  end

  def resize(state, _per_page), do: state

  defp parse_size("all"), do: {:ok, :all}

  defp parse_size(value) do
    case Integer.parse(value) do
      {number, ""} -> {:ok, number}
      _other -> :error
    end
  end

  defp first_visible(%{per_page: :all}), do: 1
  defp first_visible(%{page: page, per_page: per_page}), do: (page - 1) * per_page + 1

  @doc """
  Applies a pager event to a map of `table => state`.

  A page with several tables holds one state per table, and both events name
  the table they came from, so the whole routing is a map update. Written once
  here because five pages otherwise carry the same two `handle_event` clauses,
  and the fifth copy is where the guard gets left off.

  An event naming a table the page does not have is ignored rather than
  allowed to raise: the value crosses the wire, so it is arbitrary.
  """
  @spec apply_event(states :: %{String.t() => t()}, params :: map()) :: %{String.t() => t()}
  def apply_event(states, %{"table" => table, "page" => page})
      when is_map_key(states, table) do
    Map.update!(states, table, &to_page(&1, page))
  end

  def apply_event(states, %{"table" => table, "per_page" => per_page})
      when is_map_key(states, table) do
    Map.update!(states, table, &resize(&1, per_page))
  end

  def apply_event(states, _params), do: states

  attr :meta, :map, required: true
  attr :table, :string, required: true, doc: "which table, when a page has several"
  attr :event, :string, default: "paginate"
  attr :size_event, :string, default: "page_size"
  attr :target, :any, default: nil, doc: "optional LiveComponent event target"

  @doc """
  The control under a table: what is on screen, how to move, how many to show.

  Ends rather than numbers. A numbered strip needs a windowing rule the moment
  a corpus passes a few hundred rows, and every such rule has an arbitrary
  elision in it; "Page 3 of 19" reads the same at nineteen pages and at
  nineteen hundred.

  The whole control renders only when there is something to page through — see
  `paged?` in the moduledoc.
  """
  @spec pager(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def pager(assigns) do
    ~H"""
    <%!--
      `px-4 py-3` and a top border, matching `panel/1`'s header: the panel body
      is flush by design, so a footer that sets its own padding is the only way
      this lines up with the title above it.
    --%>
    <div
      :if={@meta.paged?}
      id={"#{@table}-pager"}
      class="ix-pager flex-wrap border-t border-base-300 px-4 py-3"
    >
      <%!--
        The count is the honest part of a pager: a table that shows twenty-five
        rows without saying it holds four hundred reads as a complete answer.
      --%>
      <span id={"#{@table}-pager-range"} class="tabular-nums text-base-content/60">
        {@meta.from}–{@meta.to} of {@meta.total}
      </span>

      <div class="flex items-center gap-3">
        <div class="join">
          <.pager_step
            table={@table}
            event={@event}
            target={@target}
            page={1}
            disabled={@meta.page == 1}
            name="first"
            icon="hero-chevron-double-left"
            label="First page"
          />
          <.pager_step
            table={@table}
            event={@event}
            target={@target}
            page={@meta.page - 1}
            disabled={@meta.page == 1}
            name="prev"
            icon="hero-chevron-left"
            label="Previous page"
          />
          <span
            id={"#{@table}-pager-position"}
            class="btn btn-sm join-item pointer-events-none tabular-nums font-normal"
          >
            Page {@meta.page} of {@meta.pages}
          </span>
          <.pager_step
            table={@table}
            event={@event}
            target={@target}
            page={@meta.page + 1}
            disabled={@meta.page == @meta.pages}
            name="next"
            icon="hero-chevron-right"
            label="Next page"
          />
          <.pager_step
            table={@table}
            event={@event}
            target={@target}
            page={@meta.pages}
            disabled={@meta.page == @meta.pages}
            name="last"
            icon="hero-chevron-double-right"
            label="Last page"
          />
        </div>

        <%!--
          A form, not a bare select with `phx-value-table`: `phx-value-*` is not
          sent with a change event, and the table name is the only thing telling
          a page with three tables which one resized.
        --%>
        <form
          id={"#{@table}-pager-size-form"}
          phx-change={@size_event}
          phx-target={@target}
          class="flex items-center gap-2"
        >
          <input type="hidden" name="table" value={@table} />
          <label for={"#{@table}-pager-size"} class="text-xs text-base-content/60">Rows</label>
          <IxwayWeb.CoreComponents.native_picker
            id={"#{@table}-pager-size"}
            name="per_page"
            class="select select-xs select-bordered w-20 cursor-pointer"
          >
            <option
              :for={option <- @meta.options}
              value={to_string(option)}
              selected={@meta.per_page == option}
            >
              {if option == :all, do: "All", else: option}
            </option>
          </IxwayWeb.CoreComponents.native_picker>
        </form>
      </div>
    </div>
    """
  end

  attr :table, :string, required: true
  attr :event, :string, required: true
  attr :target, :any, default: nil
  attr :page, :integer, required: true
  attr :disabled, :boolean, required: true
  attr :name, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true

  # Disabled rather than absent at the ends: a control that vanishes moves the
  # three next to it, so the button under the cursor changes identity mid-click.
  defp pager_step(assigns) do
    ~H"""
    <button
      id={"#{@table}-pager-#{@name}"}
      type="button"
      phx-click={@event}
      phx-target={@target}
      phx-value-table={@table}
      phx-value-page={@page}
      disabled={@disabled}
      aria-label={@label}
      class="btn btn-sm join-item"
    >
      <.icon name={@icon} class="size-4" />
    </button>
    """
  end
end
