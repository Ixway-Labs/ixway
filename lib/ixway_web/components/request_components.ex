defmodule IxwayWeb.RequestComponents do
  @moduledoc """
  The request table, shared by the pages that show requests.

  Extracted when `/sessions/:id` grew a request table of its own, so the two
  cannot disagree about what a column means. The filters above both tables
  are the shared bar (`IxwayWeb.FilterComponents.filter_bar/1`, with the URL
  codec in `IxwayWeb.Filters`): a filter has *rules* in it — `unpriced` is a
  filter value rather than a range bound, an empty backend selection is no
  constraint — and one codec is one place for them.

  The table owns no state. The page decides what it scopes and where the
  rows came from; this only draws.
  """

  use Phoenix.Component
  use IxwayWeb, :verified_routes

  import IxwayWeb.CoreComponents, only: [icon: 1]

  import IxwayWeb.DashboardComponents,
    only: [drill: 1, duration: 1, empty_state: 1, short_id: 1, sort_header: 1, status_badge: 1]

  import IxwayWeb.DashboardMetrics, only: [money: 1, token_count: 1]

  alias Ixway.Pricing
  alias Ixway.Query.Filter
  alias IxwayWeb.Drill
  alias IxwayWeb.{Terms, TimeText}

  # One prefix rather than three ids: the table, its body and its empty state
  # are a set, and naming them separately is three chances to give one of them
  # the other page's name.
  attr :prefix, :string, default: "requests"
  attr :rows, :any, required: true, doc: "a stream, or a list of {dom_id, request}"
  attr :stream, :boolean, default: false
  attr :session_column, :boolean, default: true, doc: "false when every row is one session"
  attr :empty, :boolean, required: true
  attr :sort, :any, default: nil, doc: "a `{field, direction}` to make the headers sortable"
  attr :table, :string, default: "requests"
  attr :sort_event, :string, default: "sort"

  attr :scope, :atom,
    default: :org,
    values: [:org, :mine],
    doc: "`:mine` keeps every link inside Personal"

  attr :via, :atom,
    default: nil,
    doc: "an entity page's own origin, which its rows carry instead of the scope's (ADR-0216)"

  @doc """
  The request table.

  Takes `{dom_id, request}` pairs so a page can hand it either a LiveView
  stream or a plain list. `/requests` folds arrivals in and wants the stream;
  a session page re-queries, because its numbers are joined and derived and
  folding a tail row into them would mean reimplementing derivation in the view.
  """
  @spec request_rows(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def request_rows(assigns) do
    ~H"""
    <%!--
      Ids on both halves so a test can assert the empty state *goes* when a row
      lands — an empty state lingering over a populated table is the failure
      mode this page had before it listened at all.
    --%>
    <div :if={@empty} id={"#{@prefix}-empty"}>
      <.empty_state reason={:filtered} title="No requests match these filters" clear_event={nil}>
        Matching requests appear here as they finish.
      </.empty_state>
    </div>

    <div class={["overflow-x-auto", @empty && "hidden"]}>
      <table data-pagination="server" id={"#{@prefix}-table"} class="table table-sm table-pin-rows">
        <thead>
          <tr :if={is_nil(@sort)}>
            <th>Model</th>
            <th>Status</th>
            <th :if={@session_column}>Session</th>
            <th class="text-right">{Terms.measure(:ttft)}</th>
            <th class="text-right">{Terms.measure(:duration)}</th>
            <th class="text-right" title={token_hint()}>{token_header()}</th>
            <th class="text-right">{Terms.measure(:cost)}</th>
            <th>{Terms.measure(:time)}</th>
            <th scope="col"><span class="sr-only">Request details</span></th>
          </tr>
          <tr :if={@sort}>
            <.sort_header
              :for={{label, field, align} <- columns(@session_column)}
              label={label}
              field={field}
              align={align}
              hint={if(field == :input_tokens, do: token_hint())}
              table={@table}
              sort={@sort}
              event={@sort_event}
            />
            <th scope="col"><span class="sr-only">Request details</span></th>
          </tr>
        </thead>
        <tbody id={"#{@prefix}-rows"} phx-update={@stream && "stream"}>
          <%!--
            A row for a request that has not finished. `pending` is not a
            styling flag: it says the numbers to its right do not exist yet, as
            opposed to never having been reported, which is what an em dash
            means everywhere else in this table.
          --%>
          <tr
            :for={{dom_id, request} <- @rows}
            id={dom_id}
            class={["hover:bg-base-200/50", pending?(request) && "opacity-90"]}
          >
            <td><.request_model request={request} /></td>
            <td class="whitespace-nowrap">
              <.request_status id={"#{dom_id}-status"} request={request} />
              <%!--
                Live rows know whether the response streams; a settled ledger
                row does not carry it, so the mark is only ever drawn there.
              --%>
              <span
                :if={Map.get(request, :stream)}
                id={"#{dom_id}-stream-indicator"}
                title="Streaming response"
              >
                <.icon name="hero-bolt" class="size-3.5 text-info" />
                <span class="sr-only">streamed</span>
              </span>
            </td>
            <%!--
              The session chip opens the conversation where derivation has
              built one, and the ledger narrowed to the asserted key where it
              has not yet — a different offer, and the chip says which by
              where it lands rather than by pretending both are the same page.
            --%>
            <td :if={@session_column}>
              <.short_id
                id={"#{dom_id}-session"}
                value={request.session_id}
                href={session_href(request, @scope)}
              />
            </td>
            <td class="text-right"><.duration ms={request.ttft_ms} /></td>
            <td class="text-right"><.duration ms={request.duration_ms} /></td>
            <td id={"#{dom_id}-tokens"} class="whitespace-nowrap text-right">
              <.token_count count={request.input_tokens} pending={pending?(request)} />
              <span class="text-base-content/30">→</span>
              <.token_count count={request.output_tokens} pending={pending?(request)} />
            </td>
            <td id={"#{dom_id}-cost"} class="whitespace-nowrap text-right">
              <span id={"#{dom_id}-unpriced"}>
                <.money
                  unit
                  amount={request.cost_usd}
                  unpriced={request.unpriced}
                  pending={pending?(request)}
                />
              </span>
            </td>
            <td
              id={"#{dom_id}-time"}
              class="whitespace-nowrap font-mono text-xs text-base-content/60"
              title={TimeText.format(request.requested_at, :second)}
            >
              {TimeText.display(request.requested_at, :short)}
            </td>
            <td class="text-right">
              <%!--
                Nothing to inspect until there is a row: the ledger is written
                once, at settlement — `Drill.to/2` gets no id and the cell
                renders its inert dash.
              --%>
              <.drill
                id={"#{dom_id}-drill"}
                href={
                  Drill.to(
                    {:request, if(pending?(request), do: nil, else: request.id)},
                    if(@via, do: %{via: @via}, else: ctx(@scope))
                  )
                }
                kind={:detail}
                label="Open request"
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  @doc "The requested model, any rewrite, and the selected backend."
  attr :request, :map, required: true
  attr :compact, :boolean, default: false

  @spec request_model(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def request_model(%{compact: true} = assigns) do
    ~H"""
    <span
      class="block truncate font-medium leading-tight"
      title={@request.requested_model || @request.resolved_model}
    >
      {@request.requested_model || @request.resolved_model || "Model not recorded"}
    </span>
    <span
      :if={@request.requested_model && rewritten?(@request)}
      class="block truncate text-xs text-base-content/70"
      title={"Resolved model: #{@request.resolved_model}"}
    >
      → {@request.resolved_model}
    </span>
    """
  end

  def request_model(assigns) do
    ~H"""
    <div class="flex items-center gap-1.5 whitespace-nowrap">
      <span :if={@request.requested_model} class="font-medium">
        {@request.requested_model}
      </span>
      <span
        :if={is_nil(@request.requested_model)}
        class="text-base-content/60"
        title="The request named no model, or was refused before one was recorded"
      >
        model not recorded
      </span>
      <.icon
        :if={rewritten?(@request)}
        name="hero-arrow-right"
        class="size-3 text-base-content/40"
      />
      <span :if={rewritten?(@request)} class="text-base-content/70">
        {@request.resolved_model}
      </span>
      <span :if={@request.backend_id} class="text-xs text-base-content/60">
        @<IxwayWeb.ProviderName.name backend={@request.backend_id} />
      </span>
    </div>
    """
  end

  @doc "The request outcome, including in-flight and interrupted requests."
  attr :request, :map, required: true
  attr :id, :string, default: nil, doc: "the id of the outcome badge itself"

  @spec request_status(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def request_status(assigns) do
    ~H"""
    <span
      :if={pending?(@request)}
      id={@id}
      class="badge badge-sm gap-1 whitespace-nowrap badge-info badge-soft"
      title="Proxying now — this row was painted when the request was dispatched"
    >
      <span class="loading loading-spinner loading-xs"></span> in flight
    </span>
    <.status_badge
      :if={!pending?(@request)}
      id={@id}
      status={@request.status}
      http_status={@request.http_status}
      error={Map.get(@request, :error)}
    />
    <span
      :if={@request.interrupted}
      class="badge badge-warning badge-xs ml-1"
      title="The stream did not terminate normally — output was billed and discarded"
    >
      cut
    </span>
    """
  end

  @doc """
  Where a request row's session chip lands: the derived conversation when
  derivation has run, else the ledger narrowed to the asserted key, else
  nowhere. Public because the tail and the routing page draw the same cell
  from the same two ids. In `:mine` scope the ledger is Personal's.
  """
  @spec session_href(row :: map(), scope :: :org | :mine) :: String.t() | nil
  def session_href(row, scope \\ :org)

  def session_href(%{derived_session_id: derived}, scope) when is_binary(derived),
    do: Drill.to({:session, derived}, ctx(scope))

  def session_href(%{session_id: asserted}, scope) when is_binary(asserted) do
    filter = Filter.put(Filter.new(:requests), {:asserted_session_id, :eq, asserted})

    case scope do
      :org -> Drill.to({:requests, filter})
      :mine -> IxwayWeb.Filters.link(~p"/me/requests", filter, default_window: :week)
    end
  end

  def session_href(_row, _scope), do: nil

  @doc "The drill context of a scope: Personal links carry their origin."
  @spec ctx(scope :: :org | :mine) :: map()
  def ctx(:org), do: %{via: :requests}
  def ctx(:mine), do: %{via: :my_requests}

  # The sortable columns, and which side of the cell they sit on. `Session` is
  # only a column when the rows span more than one.
  defp columns(session_column?) do
    base = [
      {"Model", :requested_model, "left"},
      {"Status", :status, "left"}
    ]

    base = if session_column?, do: base ++ [{"Session", :session_id, "left"}], else: base

    base ++
      [
        {Terms.measure(:ttft), :ttft_ms, "right"},
        {Terms.measure(:duration), :duration_ms, "right"},
        {token_header(), :input_tokens, "right"},
        {Terms.measure(:cost), :cost_usd, "right"},
        {Terms.measure(:time), :requested_at, "left"}
      ]
  end

  @doc "The Input → Output column's header, from `Terms`."
  @spec token_header() :: String.t()
  def token_header, do: "#{Terms.measure(:input)} → #{Terms.measure(:output)}"

  @doc "What the Input → Output column holds, for its hover and assistive text."
  @spec token_hint() :: String.t()
  def token_hint,
    do:
      "#{Terms.measure(:input)}: #{Terms.measure_definition(:input)} Then #{Terms.measure(:output)}."

  @doc "Which way a request column starts when it is first clicked."
  @spec natural(field :: atom()) :: :asc | :desc
  def natural(field)
      when field in [:requested_at, :ttft_ms, :duration_ms, :input_tokens, :cost_usd],
      do: :desc

  def natural(_field), do: :asc

  @doc "Whether a row describes a request that has not finished."
  @spec pending?(request :: map()) :: boolean()
  def pending?(request), do: Map.get(request, :pending, false)

  ## Row normalisation
  #
  # The tables above render plain maps, not schema structs, and every page that
  # feeds them builds those maps here. One shape, one place: a normaliser
  # copied per page is a second place for a field to drift out of agreement
  # with what the template reads, and a missing key is a KeyError at render
  # time rather than a compile error.

  @doc """
  THE row shape a settled ledger record renders as — both list pages
  (`/requests` and a session's request table) build their rows through this,
  so the two cannot disagree about what a column means.

  The ledger keeps timestamps (`first_byte_at`, `completed_at`) where the
  table wants durations, and nests token counts inside a JSONB `usage` map;
  this flattens both. `input_tokens` is **total** input — uncached input
  plus cache reads and writes (`Ixway.Pricing.total_input/1`) — the same
  quantity the session list sums; the provider's raw `input_tokens` meter
  means different things per provider and is not a row field.
  `uncached_input_tokens` is the part neither read from nor written to the
  cache (`Ixway.Pricing.uncached_input/1`). Both are nil when the request
  reported no input. Normalising rather than teaching the template to
  tolerate either shape is deliberate: a tolerant template fails *quietly* —
  a missing key renders as "not reported" rather than crashing, so a row can
  look complete and be wrong.

  A page that needs an extra field `Map.put`s it on the result at the call
  site rather than this function growing options — the value of one shape is
  that it is one.
  """
  @spec record_row(record :: map()) :: map()
  def record_row(record) do
    %{
      id: record.id,
      requested_at: record.requested_at,
      requested_model: record.requested_model,
      resolved_model: record.resolved_model,
      backend_id: record.backend_id,
      status: record.status,
      http_status: record.http_status,
      # Read by the status badge to present a policy refusal as one.
      error: record.error,
      interrupted: record.interrupted,
      ttft_ms: elapsed_ms(record.requested_at, record.first_byte_at),
      duration_ms: elapsed_ms(record.requested_at, record.completed_at),
      input_tokens: Pricing.total_input(Map.get(record, :usage)),
      uncached_input_tokens: uncached_input(Map.get(record, :usage)),
      output_tokens: usage(record, "output_tokens"),
      cost_usd: record.cost_usd,
      unpriced: record.unpriced,
      session_id: record.session_id,
      # The two ids a row drills by (ADR-0064): the conversation derivation
      # placed it in, and the application run that made it. Both are nil
      # until their background writer lands, and a nil is "no link yet".
      derived_session_id: record.derived_session_id,
      trace_id: record.trace_id
    }
  end

  @doc """
  The row an in-flight request paints before it has settled, built from an
  `Ixway.Gateway.InFlight` entry.

  Every measured field is absent because none of them exists yet. `pending:
  true` is what tells a template to say "coming" rather than "never reported".
  The shape is the superset of what the three pages that show pending rows
  read — the tail reads `stream` and `saving_usd`, the request tables read
  `interrupted` — so no template can reach for a key this constructor left
  out. An extra key is harmless; a missing one crashes the page.
  """
  @spec pending_row(entry :: map()) :: map()
  def pending_row(entry) do
    %{
      id: entry.request_id,
      pending: true,
      requested_at: entry.started_at,
      requested_model: entry.requested_model,
      resolved_model: entry.resolved_model,
      backend_id: entry.backend_id,
      status: nil,
      http_status: nil,
      error: nil,
      stream: entry.stream,
      interrupted: false,
      ttft_ms: nil,
      duration_ms: nil,
      input_tokens: nil,
      uncached_input_tokens: nil,
      output_tokens: nil,
      cost_usd: nil,
      unpriced: false,
      saving_usd: nil,
      session_id: entry.session_id,
      derived_session_id: nil,
      trace_id: nil
    }
  end

  @doc """
  A token count out of a record's JSONB `usage` map.

  `usage` is nil whenever the response carried none — an error, an
  interrupted stream with no message_start, or a model we cannot parse.
  Indexing a nil would take a whole page down for one bad row. Public because
  the request inspector reads counts (`cache_read_tokens`, reasoning) that
  `record_row/1` does not carry.
  """
  @spec usage(record :: map(), key :: String.t()) :: term()
  def usage(%{usage: usage}, key) when is_map(usage), do: usage[key]
  def usage(_record, _key), do: nil

  defp uncached_input(usage) when is_map(usage), do: Pricing.uncached_input(usage)
  defp uncached_input(_usage), do: nil

  defp elapsed_ms(%DateTime{} = from, %DateTime{} = to),
    do: DateTime.diff(to, from, :millisecond)

  defp elapsed_ms(_from, _to), do: nil

  defp rewritten?(request) do
    request.resolved_model && request.resolved_model != request.requested_model
  end
end
