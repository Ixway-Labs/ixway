defmodule IxwayWeb.ReconcileLive do
  @moduledoc """
  "We computed $X, your invoice said $Y, here is the delta and why" — the
  reconciliation `mix ixway.reconcile` prints, as a page a FinOps reader can
  use without a shell.

  Reached as a tab beside Spend and Prompt cache, and from Savings, and
  deliberately not a sidebar entry of its own: it is a task a reader does
  once a billing period, not a place they watch.

  ## The file is read, never kept

  The invoice arrives as a LiveView upload through
  `IxwayWeb.MemoryUploadWriter`, so it is held in memory from the first
  chunk and never written to the upload directory; `max_file_size` bounds
  that memory. The parsed table lives in this process's assigns while the
  reader maps it and is gone when they leave. Nothing about the invoice is
  written to Postgres — the reconciliation only *reads* the ledger.

  ## One implementation

  Reading, mapping and the arithmetic are `Ixway.Billing.Invoice` and
  `Ixway.Billing.Reconciliation`, the modules the task calls. The page adds
  only what a form needs: `Invoice.read_csv/1` once, so the header can
  populate the column selects (`Invoice.suggest_columns/1` prefills them);
  `Invoice.column_values/2` for the chosen usage-type column, one select per
  distinct value (`Invoice.suggest_usage_type/1` prefills the certain ones);
  and `Invoice.from_table/2` at submit, so a file is parsed once however
  many times it is re-mapped.

  ## What stays honest

  An unmapped line is kept: it counts in the invoice total and lands in the
  volume term (or in unexplained, when it carries no tokens), and the page
  lists each one with its money so the reader can map it and run again. Unpriced requests are outside the computed total —
  the "Spend (computed)" tile says how many — and their estimate at the invoice's
  own rate is labelled an estimate, never folded into the difference.
  Requests the pricing policy costed ($0.00 by policy or an estimated API
  equivalent, ADR-0300) were no provider's charge: they are left out of the
  computed total too, and counted beside it. A
  malformed file is refused with the line it is on, never read as zeros.

  The download is the result on screen: built from the same result map, sent
  to the browser with `push_event/3` and saved by a colocated hook, since
  there is no stored invoice for a controller to read it back from.
  """

  use IxwayWeb, :live_view

  import IxwayWeb.OverviewShared, only: [pricing_settings_path: 0]

  alias Ixway.Billing.{Invoice, Reconciliation}
  alias Ixway.Gateway.Registry
  alias Ixway.Query.Filter
  alias IxwayWeb.{Charts, CSV, DataTable, Drill, Filters, MemoryUploadWriter, ScopeLine, Terms}

  # A monthly export by model and usage type is kilobytes; daily granularity
  # for a large organization is a megabyte or two. The parsed table is held
  # in this process while it is mapped, so the ceiling is also its memory.
  @max_bytes 5_000_000

  @every_backend "*"

  # A usage-type column has a handful of distinct values. Hundreds means
  # another column was chosen, and a select per value would bury the form.
  @max_usage_values 200

  # The form field that names each of `Invoice.column_keys/0`.
  @column_fields [
    model: :model_column,
    usage_type: :usage_column,
    tokens: :tokens_column,
    usd: :usd_column
  ]

  @impl true
  def mount(_params, _session, socket) do
    backends = Registry.backends()

    {:ok,
     socket
     |> assign(:page_title, "Reconcile")
     |> assign(:backends, backends)
     |> assign(:invoice, nil)
     |> assign(:read_error, nil)
     |> assign(:usage_values, [])
     |> assign(:usage_column, nil)
     |> assign(:choices, %{})
     |> assign(:report, nil)
     |> assign(:run_error, nil)
     |> assign(:upload_form, to_form(%{}, as: :upload))
     |> assign(:form, to_form(default_params(backends, Date.utc_today()), as: :reconcile))
     |> allow_upload(:invoice,
       accept: ~w(.csv),
       max_entries: 1,
       max_file_size: @max_bytes,
       auto_upload: true,
       progress: &read_invoice/3,
       writer: fn _name, _entry, _socket -> {MemoryUploadWriter, []} end
     )}
  end

  defp default_params(backends, today) do
    {first_day, last_day} = last_calendar_month(today)

    %{
      "backend" => default_backend(backends),
      "first_day" => Date.to_iso8601(first_day),
      "last_day" => Date.to_iso8601(last_day)
    }
  end

  # The period an invoice most often covers when someone sits down to
  # reconcile it: the month that just closed.
  defp last_calendar_month(today) do
    first_day = today |> Date.beginning_of_month() |> Date.add(-1) |> Date.beginning_of_month()
    {first_day, Date.end_of_month(first_day)}
  end

  # One backend is the only sensible answer; more than one is a choice the
  # reader has to make, because the wrong one reports its traffic as volume.
  defp default_backend([backend]), do: backend.id
  defp default_backend(_backends), do: ""

  # The tab from Spend or Prompt cache carries their window only when it is
  # exactly one calendar month (`IxwayWeb.Layouts.page_tabs/1`), and that
  # month is the period the form opens on. Anything else leaves the default.
  # Read on arrival only — the page never patches its own URL — so the period
  # is the form's from then on and a date the reader types stays typed.
  @impl true
  def handle_params(params, _uri, socket) do
    range = Filters.parse(params, [:window], entity: :requests).time_range

    case Filters.calendar_month(range, DateTime.utc_now()) do
      nil ->
        {:noreply, socket}

      {first_day, last_day} ->
        period = %{
          "first_day" => Date.to_iso8601(first_day),
          "last_day" => Date.to_iso8601(last_day)
        }

        {:noreply, put_form(socket, Map.merge(socket.assigns.form.params, period))}
    end
  end

  ## Events

  defp authorized_handle_event("upload", _params, socket), do: {:noreply, socket}

  defp authorized_handle_event("validate", %{"reconcile" => params}, socket) do
    {:noreply, socket |> record_choices(params) |> put_form(Map.delete(params, "usage"))}
  end

  defp authorized_handle_event("reconcile", %{"reconcile" => params}, socket) do
    socket = socket |> record_choices(params) |> put_form(Map.delete(params, "usage"))

    case request(socket.assigns) do
      {:ok, request} ->
        {:noreply, run(socket, request)}

      {:error, errors} ->
        {:noreply,
         socket
         |> put_form(socket.assigns.form.params, errors)
         |> assign(:report, nil)
         |> assign(:run_error, nil)}
    end
  end

  defp authorized_handle_event("download", _params, %{assigns: %{report: %{} = report}} = socket) do
    {:ok, _} = Ixway.Access.audit(socket.assigns.current_scope, :export_aggregate, nil, :allowed)

    {:noreply,
     push_event(socket, "reconcile:download", %{
       filename: filename(report),
       content: Enum.map_join(csv_rows(report), &CSV.line/1)
     })}
  end

  defp authorized_handle_event("download", _params, socket), do: {:noreply, socket}

  defp read_invoice(:invoice, %{done?: false}, socket), do: {:noreply, socket}

  defp read_invoice(:invoice, entry, socket) do
    contents =
      consume_uploaded_entry(socket, entry, fn %{contents: contents} -> {:ok, contents} end)

    {:noreply, load_invoice(socket, entry.client_name, contents)}
  end

  defp load_invoice(socket, filename, contents) do
    socket = socket |> assign(:report, nil) |> assign(:run_error, nil)

    case Invoice.read_csv(contents) do
      {:ok, table} ->
        suggested =
          table.header
          |> Invoice.suggest_columns()
          |> Map.new(fn {key, name} ->
            {Atom.to_string(Keyword.fetch!(@column_fields, key)), name || ""}
          end)

        socket
        |> assign(:invoice, %{filename: filename, table: table, lines: length(table.rows)})
        |> assign(:usage_column, nil)
        |> assign(:read_error, nil)
        |> assign(:choices, %{})
        |> put_form(Map.merge(socket.assigns.form.params, suggested))

      {:error, reason} ->
        socket
        |> assign(:invoice, nil)
        |> assign(:usage_values, [])
        |> assign(:usage_column, nil)
        |> assign(:read_error, %{filename: filename, message: Invoice.error_message(reason)})
    end
  end

  ## The form

  # The mapping selects are named by position, because a provider's label
  # can hold anything a form key cannot. Positions are read against the
  # values that were on screen when the reader chose, before the list is
  # recomputed.
  defp record_choices(socket, %{"usage" => usage}) when is_map(usage) do
    chosen =
      socket.assigns.usage_values
      |> Enum.with_index()
      |> Enum.flat_map(fn {value, index} ->
        case Map.fetch(usage, Integer.to_string(index)) do
          {:ok, choice} -> [{value, allowed_choice(choice)}]
          :error -> []
        end
      end)

    update(socket, :choices, &Map.merge(&1, Map.new(chosen)))
  end

  defp record_choices(socket, _params), do: socket

  defp allowed_choice(choice), do: if(choice in Invoice.usage_types(), do: choice, else: "")

  # A value the reader has not touched takes the certain suggestion; one
  # they set, including to "leave unmapped", keeps what they set — across a
  # change of column and back.
  defp put_form(socket, params, errors \\ []) do
    socket = put_usage_values(socket, params["usage_column"])
    values = socket.assigns.usage_values

    choices =
      Enum.reduce(values, socket.assigns.choices, fn value, choices ->
        Map.put_new_lazy(choices, value, fn -> Invoice.suggest_usage_type(value) || "" end)
      end)

    socket
    |> assign(:choices, choices)
    |> assign(:form, to_form(params, as: :reconcile, errors: errors))
  end

  # A walk of every row, so only when the usage-type column changes — not
  # on every keystroke in a date field.
  defp put_usage_values(%{assigns: %{usage_column: column}} = socket, column), do: socket

  defp put_usage_values(%{assigns: %{invoice: nil}} = socket, _column),
    do: assign(socket, usage_values: [], usage_column: nil)

  defp put_usage_values(socket, column) when column in [nil, ""],
    do: assign(socket, usage_values: [], usage_column: column)

  defp put_usage_values(socket, column) do
    values = Invoice.column_values(socket.assigns.invoice.table, column)
    assign(socket, usage_values: values, usage_column: column)
  end

  defp request(%{invoice: nil}), do: {:error, []}

  defp request(assigns) do
    params = assigns.form.params
    header = assigns.invoice.table.header

    {backend, backend_errors} = backend(params["backend"], assigns.backends)
    {period, period_errors} = period(params["first_day"], params["last_day"])
    {columns, column_errors} = columns(params, header)
    usage_errors = usage_errors(assigns.usage_values)

    case backend_errors ++ period_errors ++ column_errors ++ usage_errors do
      [] -> {:ok, %{backend: backend, period: period, columns: columns}}
      errors -> {:error, errors}
    end
  end

  defp backend(@every_backend, _backends), do: {:every, []}

  defp backend(id, _backends) when id in [nil, ""],
    do: {nil, [backend: {"Choose a backend.", []}]}

  defp backend(id, backends) do
    case Enum.find(backends, &(&1.id == id)) do
      nil -> {nil, [backend: {"Choose a backend from the list.", []}]}
      backend -> {backend, []}
    end
  end

  defp period(first, last) do
    case {date(first), date(last)} do
      {{:ok, first_day}, {:ok, last_day}} ->
        if Date.compare(last_day, first_day) == :lt,
          do: {nil, [last_day: {"The last day comes before the first.", []}]},
          else: {{first_day, last_day}, []}

      {first_day, last_day} ->
        {nil, date_error(:first_day, first_day) ++ date_error(:last_day, last_day)}
    end
  end

  defp date(value) when is_binary(value), do: Date.from_iso8601(value)
  defp date(_value), do: {:error, :missing}

  defp date_error(_field, {:ok, _date}), do: []
  defp date_error(field, _error), do: [{field, {"Enter a date.", []}}]

  # Each column once: a column read as both the tokens and the amount
  # produces a reconciliation, just not of this invoice.
  defp columns(params, header) do
    {columns, {errors, _used}} =
      Enum.map_reduce(@column_fields, {[], MapSet.new()}, fn {key, field}, {errors, used} ->
        name = params[Atom.to_string(field)]

        cond do
          name not in header ->
            {{key, name}, {[{field, {"Choose a column.", []}} | errors], used}}

          MapSet.member?(used, name) ->
            {{key, name}, {[{field, {"That column is already used above.", []}} | errors], used}}

          true ->
            {{key, name}, {errors, MapSet.put(used, name)}}
        end
      end)

    {columns, Enum.reverse(errors)}
  end

  defp usage_errors(values) when length(values) > @max_usage_values do
    [
      usage_column:
        {"This column has %{count} different values; choose the one that names the usage type.",
         [count: length(values)]}
    ]
  end

  defp usage_errors(_values), do: []

  ## Reconciling

  defp run(socket, request) do
    %{invoice: invoice, choices: choices, usage_values: values} = socket.assigns
    {first_day, last_day} = request.period

    # An explicit "leave unmapped" is a `nil` in the map rather than a
    # missing key, so a label that happens to spell our vocabulary is left
    # unmapped when the reader said so.
    usage_types =
      Map.new(values, fn value ->
        {value, if(choices[value] in ["", nil], do: nil, else: choices[value])}
      end)

    opts = [
      provider: provider(request.backend),
      from: DateTime.new!(first_day, ~T[00:00:00], "Etc/UTC"),
      to: DateTime.new!(Date.add(last_day, 1), ~T[00:00:00], "Etc/UTC"),
      columns: request.columns,
      usage_types: usage_types
    ]

    case Invoice.from_table(invoice.table, opts) do
      {:ok, parsed} ->
        result = Reconciliation.reconcile(parsed, backend_id: backend_id(request.backend))

        socket
        |> assign(:run_error, nil)
        |> assign(:report, %{
          result: result,
          backend: backend_label(request.backend),
          backend_id: backend_id(request.backend),
          first_day: first_day,
          last_day: last_day,
          filename: invoice.filename,
          read_at: DateTime.utc_now()
        })

      {:error, reason} ->
        socket |> assign(:report, nil) |> assign(:run_error, Invoice.error_message(reason))
    end
  end

  defp backend_id(:every), do: nil
  defp backend_id(backend), do: backend.id

  defp provider(:every), do: "every backend"
  defp provider(%{provider: nil} = backend), do: backend.id
  defp provider(backend), do: to_string(backend.provider)

  defp backend_label(:every), do: "every backend"
  defp backend_label(backend), do: backend.id

  ## The download

  @csv_header ~w(backend period_from period_to row model usage_type invoice_usage_type
                 invoice_tokens computed_tokens invoiced_usd computed_usd difference_usd
                 volume_usd rate_usd unexplained_usd unpriced_requests unpriced_estimate_usd
                 policy_requests policy_estimated_usd)

  @doc """
  The reconciliation on screen as CSV rows: a `total` row with the headline
  figures and the unpriced estimate, a `line` row per model and usage type,
  and an `unmapped` row per invoice line left unmapped (already inside the
  `line` rows' money — listed so the labels can be read). The period is the
  instants the ledger was read between, the upper bound exclusive. A blank
  amount is unknown, never zero.
  """
  @spec csv_rows(report :: map()) :: [[term()]]
  def csv_rows(%{result: result} = report) do
    lead = [report.backend, result.from, result.to]

    total =
      lead ++
        [
          "total",
          nil,
          nil,
          nil,
          result.rows |> Enum.map(& &1.invoice_tokens) |> Enum.sum(),
          result.rows |> Enum.map(& &1.computed_tokens) |> Enum.sum(),
          result.invoice_usd,
          result.computed_usd,
          result.delta_usd,
          result.volume_usd,
          result.rate_usd,
          result.unexplained_usd,
          result.unpriced.requests,
          result.unpriced.estimated_usd,
          result.policy.requests,
          result.policy.estimated_usd
        ]

    lines =
      Enum.map(result.rows, fn row ->
        lead ++
          [
            "line",
            row.model,
            row.usage_type,
            nil,
            row.invoice_tokens,
            row.computed_tokens,
            row.invoice_usd,
            row.computed_usd,
            row.delta_usd,
            row.volume_usd,
            row.rate_usd,
            nil,
            nil,
            nil
          ]
      end)

    unmapped =
      Enum.map(result.unmapped, fn line ->
        lead ++
          ["unmapped", line.model, nil, line.raw_usage_type, line.tokens] ++
          [nil, line.usd, nil, nil, nil, nil, nil, nil, nil]
      end)

    [@csv_header, total | lines ++ unmapped]
  end

  defp filename(report) do
    slug =
      report.backend
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

    CSV.filename("reconciliation-" <> slug, {report.result.from, report.result.to})
  end

  ## Rendering

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:reconcile}
    >
      <.page_heading
        title="Reconcile"
        scope={scope_line(@report, @invoice)}
        ask={%{page: "Reconcile"}}
        current_scope={@current_scope}
      >
        <:info label="About reconciling">
          Compare a provider's invoice with what this deployment computed for the same backend and
          period, and see where any difference comes from.
        </:info>
      </.page_heading>
      <Layouts.page_tabs active={:reconcile} />

      <.panel
        title="Invoice"
        subtitle="CSV export, up to 5 MB"
      >
        <:info label="About the invoice file">
          The provider's usage and charges as a CSV. It is read in memory and never stored.
        </:info>
        <div class="space-y-3 p-4">
          <.form
            for={@upload_form}
            id="invoice-upload-form"
            phx-change="upload"
            phx-submit="upload"
          >
            <div
              class="rounded-box border border-dashed border-base-300 px-3 py-4 transition-colors hover:bg-base-200/40"
              phx-drop-target={@uploads.invoice.ref}
            >
              <label class="flex flex-wrap items-center gap-3 text-sm">
                <.live_file_input upload={@uploads.invoice} class="file-input file-input-sm" />
                <span class="text-xs text-base-content/65">
                  Choose the invoice CSV, or drop it here. One row per model and usage type is
                  what the comparison reads.
                </span>
              </label>
              <div id="invoice-upload-errors">
                <p
                  :for={error <- upload_errors(@uploads.invoice)}
                  class="mt-2 text-xs text-error"
                >
                  {upload_error(error)}
                </p>
                <%= for entry <- @uploads.invoice.entries do %>
                  <p
                    :for={error <- upload_errors(@uploads.invoice, entry)}
                    class="mt-2 text-xs text-error"
                  >
                    {entry.client_name}: {upload_error(error)}
                  </p>
                <% end %>
              </div>
            </div>
          </.form>

          <div
            :if={@read_error}
            id="invoice-read-error"
            role="alert"
            class="alert alert-error alert-soft items-start text-sm"
          >
            <.icon name="hero-exclamation-circle" class="size-4 shrink-0" />
            <span>
              <span class="font-medium">{@read_error.filename} could not be read.</span>
              {@read_error.message} Fix the export and choose it again.
            </span>
          </div>

          <p :if={@invoice} id="invoice-read" class="flex items-center gap-2 text-sm">
            <.icon name="hero-document-check" class="size-4 text-success" />
            <span>
              Read <span class="font-medium">{@invoice.filename}</span>: {shape(@invoice)}
            </span>
          </p>
        </div>
      </.panel>

      <.form
        :if={@invoice}
        for={@form}
        id="reconcile-form"
        phx-change="validate"
        phx-submit="reconcile"
        class="space-y-4"
      >
        <.panel title="Invoice coverage" subtitle="Backend and period">
          <div class="grid gap-x-4 p-4 md:grid-cols-3">
            <.input
              field={@form[:backend]}
              type="select"
              label="Backend"
              prompt="Choose a backend"
              options={backend_options(@backends)}
            />
            <.input field={@form[:first_day]} type="date" label="First day (UTC)" />
            <.input field={@form[:last_day]} type="date" label="Last day (UTC)" />
            <span class="text-xs text-base-content/60 md:col-span-3">
              <.info label="About the backend choice">
                Choose the backend that fronts this provider account. Every backend compares the
                invoice with all of this deployment's traffic, so other providers' spend shows up as
                a volume difference.
              </.info>
            </span>
          </div>
        </.panel>

        <.panel
          title="Columns"
          subtitle="One column per fact"
        >
          <:info label="About the columns">
            Which of the file's columns holds each fact. Prefilled where a column's name says what
            it holds.
          </:info>
          <div class="grid gap-x-4 p-4 md:grid-cols-2 xl:grid-cols-4">
            <.input
              field={@form[:model_column]}
              type="select"
              label="Model"
              prompt="Choose a column"
              options={column_options(@invoice.table.header)}
            />
            <.input
              field={@form[:usage_column]}
              type="select"
              label="Usage type"
              prompt="Choose a column"
              options={column_options(@invoice.table.header)}
            />
            <.input
              field={@form[:tokens_column]}
              type="select"
              label="Tokens"
              prompt="Choose a column"
              options={column_options(@invoice.table.header)}
            />
            <.input
              field={@form[:usd_column]}
              type="select"
              label="Amount (USD)"
              prompt="Choose a column"
              options={column_options(@invoice.table.header)}
            />
          </div>
        </.panel>

        <.panel
          :if={@usage_values != [] and length(@usage_values) <= max_usage_values()}
          title="Usage type mapping"
          subtitle="Invoice labels and their meaning"
        >
          <:info label="About usage types">
            What each of the invoice's usage types means here. A line left unmapped is still
            counted and reported.
          </:info>
          <div class="overflow-x-auto">
            <%!-- sort: none — a mapping form in the file's own order --%>
            <%!-- drill: none — a mapping form over the file's labels, not recorded traffic --%>
            <table id="reconcile-usage" class="table table-sm">
              <thead>
                <tr>
                  <th>On the invoice</th>
                  <th>Counts as</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={{value, index} <- Enum.with_index(@usage_values)} id={"usage-row-#{index}"}>
                  <td class="align-middle">
                    <span :if={value != ""} class="font-mono text-xs">{value}</span>
                    <span :if={value == ""} class="text-base-content/50">(blank)</span>
                  </td>
                  <td class="w-72">
                    <.input
                      type="select"
                      id={"reconcile-usage-#{index}"}
                      name={"reconcile[usage][#{index}]"}
                      value={@choices[value]}
                      options={usage_options()}
                      class="select select-sm w-full"
                      aria-label={"What #{if value == "", do: "(blank)", else: value} counts as"}
                    />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.panel>

        <div class="flex flex-wrap items-center gap-3">
          <.button id="reconcile-submit" variant="primary" phx-disable-with="Reconciling…">
            <.icon name="hero-scale" class="size-4" /> Reconcile
          </.button>
          <span :if={@form.errors != []} id="reconcile-form-errors" class="text-sm text-error">
            Some choices above need attention.
          </span>
        </div>

        <div
          :if={@run_error}
          id="reconcile-run-error"
          role="alert"
          class="alert alert-error alert-soft text-sm"
        >
          <.icon name="hero-exclamation-circle" class="size-4 shrink-0" />
          <span>
            The invoice could not be reconciled with these columns. {@run_error}
          </span>
        </div>
      </.form>

      <section :if={@report} id="reconcile-result" class="space-y-4">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <div class="min-w-0">
            <h2 class="text-base font-semibold tracking-tight">Result</h2>
            <p id="reconcile-period" class="text-sm text-base-content/60">
              {@report.filename} against {@report.backend}, {Date.to_iso8601(@report.first_day)} to {Date.to_iso8601(
                @report.last_day
              )} (UTC, both days included).
            </p>
          </div>
          <button
            :if={Ixway.Access.allowed?(@current_scope, :export_aggregate)}
            type="button"
            id="reconcile-download"
            phx-click="download"
            phx-hook=".DownloadReconciliation"
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" /> Download CSV
          </button>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".DownloadReconciliation">
            export default {
              mounted() {
                this.handleEvent("reconcile:download", ({filename, content}) => {
                  const blob = new Blob([content], {type: "text/csv;charset=utf-8"})
                  const url = URL.createObjectURL(blob)
                  const link = document.createElement("a")
                  link.href = url
                  link.download = filename
                  document.body.appendChild(link)
                  link.click()
                  link.remove()
                  setTimeout(() => URL.revokeObjectURL(url), 0)
                })
              }
            }
          </script>
        </div>

        <div class="ix-stats">
          <%!-- drill: none — totals over an uploaded invoice; the rows below open the ledger --%>
          <.stat
            id="reconcile-difference"
            label="Difference"
            icon="hero-arrows-right-left"
            tone={:hero}
            hint="Invoiced minus computed"
          >
            <.money compact amount={@report.result.delta_usd} />
          </.stat>
          <.stat id="reconcile-invoiced" label="Invoiced" icon="hero-document-text">
            <.money compact amount={@report.result.invoice_usd} />
          </.stat>
          <.stat
            id="reconcile-computed"
            label={computed_label()}
            icon="hero-calculator"
            hint={computed_hint(@report.result)}
          >
            <.money compact amount={@report.result.computed_usd} />
          </.stat>
          <.stat
            id="reconcile-unexplained"
            label="Unexplained"
            icon="hero-question-mark-circle"
            tone={unexplained_tone(@report.result.unexplained_usd)}
          >
            <.money compact amount={@report.result.unexplained_usd} />
            <:info label="About unexplained">Neither volume nor rate accounts for it.</:info>
          </.stat>
        </div>

        <.panel
          viz="reconcile-breakdown-viz"
          title="Difference by cause"
          subtitle="Computed to invoiced"
        >
          <:info label="About the difference">
            Volume and rate add up to the difference; whatever they do not is unexplained.
          </:info>
          <.viz panel_toggle id="reconcile-breakdown-viz" label="Computed to invoiced">
            <:chart>
              <Charts.baseline_waterfall
                :if={waterfall?(@report.result)}
                id="reconcile-waterfall"
                baseline={%{label: computed_label(), value: @report.result.computed_usd}}
                steps={[
                  %{label: "Volume", value: @report.result.volume_usd},
                  %{label: "Rate", value: @report.result.rate_usd},
                  %{label: "Unexplained", value: @report.result.unexplained_usd}
                ]}
                result="Invoiced"
                unit={:usd}
                label="Computed spend to the invoice: volume, rate and unexplained differences"
              />
              <p :if={!waterfall?(@report.result)} class="p-4 text-sm text-base-content/60">
                —
              </p>
            </:chart>
            <:table>
              <dl id="reconcile-breakdown" class="divide-y divide-base-300">
                <div
                  id="reconcile-volume"
                  class="grid gap-1 px-4 py-3 sm:grid-cols-[10rem_8rem_1fr]"
                >
                  <dt class="text-sm font-medium">
                    Volume
                    <.info label="About volume">
                      Tokens on the invoice that never went through this gateway, or traffic
                      recorded here that the invoice does not cover.
                    </.info>
                  </dt>
                  <dd class="text-sm font-semibold">
                    <.money amount={@report.result.volume_usd} />
                  </dd>
                </div>
                <div
                  id="reconcile-rate"
                  class="grid gap-1 px-4 py-3 sm:grid-cols-[10rem_8rem_1fr]"
                >
                  <dt class="text-sm font-medium">
                    Rate
                    <.info label="About rate">
                      The provider charged a different rate than the price table holds. A steady
                      gap is usually a negotiated price waiting to be declared in <.link
                        navigate={pricing_settings_path()}
                        class="link"
                      >Settings</.link>.
                    </.info>
                  </dt>
                  <dd class="text-sm font-semibold"><.money amount={@report.result.rate_usd} /></dd>
                </div>
                <div
                  id="reconcile-unexplained-row"
                  class="grid gap-1 px-4 py-3 sm:grid-cols-[10rem_8rem_1fr]"
                >
                  <dt class="text-sm font-medium">
                    Unexplained
                    <.info label="About unexplained differences">
                      A difference on a line neither term could decompose. Worth reading line by
                      line rather than rounding away.
                    </.info>
                  </dt>
                  <dd class="text-sm font-semibold">
                    <.money amount={@report.result.unexplained_usd} />
                  </dd>
                </div>
              </dl>
            </:table>
          </.viz>
        </.panel>

        <div
          :if={@report.result.unmapped_lines > 0}
          id="reconcile-unmapped"
          role="status"
          class="alert alert-warning alert-soft items-start text-sm"
        >
          <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
          <span>
            {unmapped_lead(@report.result.unmapped_lines)}
            <.money amount={@report.result.unmapped_usd} />
            {unmapped_tail(@report.result.unmapped_lines)}
          </span>
        </div>
        <p
          :if={@report.result.unmapped_lines == 0}
          id="reconcile-all-mapped"
          class="flex items-center gap-2 text-sm text-base-content/70"
        >
          <.icon name="hero-check-circle" class="size-4 text-success" />
          Every invoice line was mapped to a usage type.
        </p>

        <div
          :if={@report.result.unpriced.requests > 0}
          id="reconcile-unpriced"
          role="status"
          class="flex items-start gap-2 text-sm text-base-content/70"
        >
          <.icon name="hero-information-circle" class="size-4 shrink-0" />
          <span>
            {unpriced_lead(@report.result.unpriced.requests)}
            <%= if @report.result.unpriced.estimated_usd do %>
              At the invoice's own average rate that is about
              <.money amount={@report.result.unpriced.estimated_usd} estimated />
              <.basis_marker kind={:estimated} />, not part of the figures above.
            <% else %>
              {no_estimate(@report.result)}
            <% end %>
          </span>
        </div>

        <div
          :if={@report.result.policy.requests > 0}
          id="reconcile-policy"
          role="status"
          class="flex items-start gap-2 text-sm text-base-content/70"
        >
          <.icon name="hero-information-circle" class="size-4 shrink-0" />
          <span>
            {delimit(@report.result.policy.requests)} {plural(
              @report.result.policy.requests,
              "request was",
              "requests were"
            )} costed by the pricing policy, outside {computed_label()}.
            <%= if @report.result.policy.estimated_usd do %>
              Includes <.money amount={@report.result.policy.estimated_usd} estimated />
              <.basis_marker kind={:estimated} />, not billed.
            <% end %>
            <.info label="About pricing-policy requests">
              A request with no declared price, priced at $0.00 or an estimated API equivalent by your pricing policy. No provider billed it.
            </.info>
          </span>
        </div>

        <.panel
          :if={@report.result.unmapped != []}
          title="Unmapped invoice lines"
          subtitle="As on the invoice"
        >
          <%!-- drill: none — lines of an uploaded file, which exist nowhere else --%>
          <.live_component
            module={DataTable}
            id="reconcile-unmapped-lines"
            rows={unmapped_lines(@report.result.unmapped)}
            row_id={& &1.index}
          >
            <:col :let={line} label="Model" sort={:model} class="font-mono text-xs">
              {line.model}
            </:col>
            <:col :let={line} label="Usage type on the invoice" sort={:raw_usage_type}>
              <span :if={line.raw_usage_type != ""} class="font-mono text-xs">
                {line.raw_usage_type}
              </span>
              <span :if={line.raw_usage_type == ""} class="text-base-content/50">
                (blank)
              </span>
            </:col>
            <:col :let={line} label="Tokens" sort={:tokens} align="right" class="is-num">
              <.token_count count={line.tokens} />
            </:col>
            <:col :let={line} label="Amount" sort={:usd} align="right">
              <.money amount={line.usd} />
            </:col>
          </.live_component>
        </.panel>

        <.panel
          title="By model and usage type"
          subtitle="By size of difference"
        >
          <div :if={@report.result.rows == []}>
            <.empty_state reason={:none} title="Nothing to compare">
              The invoice has no lines, and nothing was recorded for this backend in this period.
            </.empty_state>
          </div>
          <%!-- Rows arrive in order of the size of the difference. --%>
          <.live_component
            :if={@report.result.rows != []}
            module={DataTable}
            id="reconcile-rows"
            rows={model_rows(@report)}
            row_id={& &1.index}
            row_drill={& &1.href}
          >
            <:col :let={row} label="Model" sort={:model} class="font-mono text-xs">
              <span title={row.href && "The requests behind the computed side"}>{row.model}</span>
            </:col>
            <:col
              :let={row}
              label="Usage type"
              sort={&(&1.usage_type && usage_label(&1.usage_type))}
              field={:usage_type}
            >
              <span :if={row.usage_type}>{usage_label(row.usage_type)}</span>
              <span :if={is_nil(row.usage_type)} class="badge badge-warning badge-sm">
                Unmapped
              </span>
            </:col>
            <:col
              :let={row}
              label="Invoiced tokens"
              sort={:invoice_tokens}
              align="right"
              class="is-num"
            >
              <.token_count count={row.invoice_tokens} />
            </:col>
            <:col
              :let={row}
              label="Computed tokens"
              sort={:computed_tokens}
              align="right"
              class="is-num"
            >
              <.token_count count={row.computed_tokens} />
            </:col>
            <:col :let={row} label="Invoiced" sort={:invoice_usd} align="right">
              <.money amount={row.invoice_usd} />
            </:col>
            <:col :let={row} label={computed_label()} sort={:computed_usd} align="right">
              <span title={computed_cell_title(row)}><.money amount={row.computed_usd} /></span>
            </:col>
            <:col :let={row} label="Volume" sort={:volume_usd} align="right">
              <.money amount={row.volume_usd} />
            </:col>
            <:col :let={row} label="Rate" sort={:rate_usd} align="right">
              <.money amount={row.rate_usd} />
            </:col>
          </.live_component>
        </.panel>
      </section>
    </Layouts.app>
    """
  end

  # A row's identity is its index into the whole list, so it does not change
  # as the reader sorts or pages.
  defp model_rows(report) do
    report.result.rows
    |> Enum.with_index()
    |> Enum.map(fn {row, index} ->
      Map.merge(row, %{index: index, href: ledger_href(row, report)})
    end)
  end

  defp unmapped_lines(lines) do
    lines |> Enum.with_index() |> Enum.map(fn {line, index} -> Map.put(line, :index, index) end)
  end

  # The computed side of a row is requests: this model, on this backend,
  # between the two instants the ledger was read. A row only the invoice
  # has has nothing behind it to open.
  defp ledger_href(%{computed_tokens: 0}, _report), do: nil

  defp ledger_href(row, report) do
    filter = Filter.put(Filter.new(:requests), {:model, :eq, row.model})

    filter =
      if report.backend_id,
        do: Filter.put(filter, {:backend, :eq, report.backend_id}),
        else: filter

    Drill.to(
      {:requests, filter},
      %{window: %{from: report.result.from, to: report.result.to}, via: :spend}
    )
  end

  defp max_usage_values, do: @max_usage_values

  defp backend_options(backends) do
    Enum.map(backends, &{backend_option_label(&1), &1.id}) ++
      [{"Every backend", @every_backend}]
  end

  defp backend_option_label(%{provider: provider, id: id}) when provider not in [nil, ""] do
    name = to_string(provider)
    if name == id, do: id, else: "#{id} (#{name})"
  end

  defp backend_option_label(backend), do: backend.id

  defp column_options(header), do: header |> Enum.reject(&(&1 == "")) |> Enum.uniq()

  defp usage_options do
    [{"Leave unmapped", ""} | Enum.map(Invoice.usage_types(), &{usage_label(&1), &1})]
  end

  defp usage_label("input"), do: "Input"
  defp usage_label("output"), do: "Output"
  defp usage_label("cache_read"), do: "Cache read"
  defp usage_label("cache_write"), do: "Cache write (duration not reported)"
  defp usage_label("cache_write_5m"), do: "Cache write, 5 minutes"
  defp usage_label("cache_write_1h"), do: "Cache write, 1 hour"
  defp usage_label(other), do: other

  # The invoice's own period stands where a window would: the page has no
  # window picker, the reader's two dates are the span.
  defp scope_line(nil, nil), do: ScopeLine.read(nil, "No invoice loaded", nil)
  defp scope_line(nil, invoice), do: ScopeLine.read(nil, invoice.filename, nil)

  defp scope_line(report, _invoice) do
    period = "#{Date.to_iso8601(report.first_day)} to #{Date.to_iso8601(report.last_day)} UTC"
    ScopeLine.read(nil, report.filename, report.read_at, extra: [report.backend, period])
  end

  # The waterfall needs every term: a missing one would draw a closing bar
  # that is not the invoice.
  defp waterfall?(result),
    do:
      Enum.all?([result.computed_usd, result.volume_usd, result.rate_usd, result.unexplained_usd])

  # Requests priced by a declared rate only: the unpriced and the ones the
  # pricing policy costed are counted beside the total, never inside it.
  defp computed_label, do: "#{Terms.measure(:spend)} (computed)"

  defp computed_hint(%{unpriced: %{requests: 0}, policy: %{requests: 0}}),
    do: "Requests priced by a declared rate"

  defp computed_hint(%{unpriced: %{requests: unpriced}, policy: %{requests: policy}}) do
    [
      unpriced > 0 && "#{delimit(unpriced)} unpriced #{plural(unpriced, "request", "requests")}",
      policy > 0 &&
        "#{delimit(policy)} #{plural(policy, "request", "requests")} costed by pricing policy"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" and ")
    |> then(&"Leaves out #{&1}")
  end

  defp computed_cell_title(%{computed_usd: nil}), do: "Nothing priced was recorded for this line"
  defp computed_cell_title(_row), do: nil

  defp unexplained_tone(%Decimal{} = amount),
    do: if(Decimal.equal?(amount, 0), do: :neutral, else: :warning)

  defp shape(invoice) do
    lines = invoice.lines

    "#{delimit(lines)} #{plural(lines, "line", "lines")}, #{length(invoice.table.header)} columns."
  end

  defp unmapped_lead(1), do: "1 invoice line has a usage type left unmapped. It is worth"

  defp unmapped_lead(count),
    do: "#{delimit(count)} invoice lines have a usage type left unmapped. Together they are worth"

  # Where the money lands depends on the line: volume when it carries
  # tokens, unexplained when it carries none (a credit row), since a line
  # with no tokens has no rate for either term to use.
  defp unmapped_tail(1),
    do:
      "and stays in the invoiced total, so it is part of the difference. " <>
        "Map it above and reconcile again."

  defp unmapped_tail(_count),
    do:
      "and stay in the invoiced total, so they are part of the difference. " <>
        "Map them above and reconcile again."

  defp unpriced_lead(1),
    do: "1 request in this period could not be priced, so it is not in the computed total."

  defp unpriced_lead(count) do
    "#{delimit(count)} requests in this period could not be priced, so they are not in the " <>
      "computed total."
  end

  # `Reconciliation` estimates nothing when either side has no tokens to
  # divide or multiply: the invoice (no rate to apply), or the unpriced
  # requests themselves (an errored call records none).
  defp no_estimate(result) do
    cond do
      Enum.all?(result.rows, &(&1.invoice_tokens == 0)) ->
        "The invoice carries no token counts to estimate from."

      result.unpriced.requests == 1 ->
        "It recorded no tokens to estimate from."

      true ->
        "They recorded no tokens to estimate from."
    end
  end

  defp plural(1, singular, _plural), do: singular
  defp plural(_count, _singular, plural), do: plural

  defp upload_error(:too_large), do: "that file is larger than 5 MB."
  defp upload_error(:not_accepted), do: "choose a .csv file."
  defp upload_error(:too_many_files), do: "choose one file."
  defp upload_error(_error), do: "the upload did not finish; choose the file again."
  @impl true
  def handle_event(event, params, socket) do
    IxwayWeb.AccessPolicy.event(__MODULE__, event, params, socket, fn params, socket ->
      authorized_handle_event(event, params, socket)
    end)
  end
end
