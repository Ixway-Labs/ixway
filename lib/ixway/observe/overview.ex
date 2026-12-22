defmodule Ixway.Observe.Overview do
  @moduledoc """
  One process that keeps the overview's figures current, for every viewer.

  ## Why a process instead of per-LiveView state

  Each dashboard used to subscribe to the ingest tail and fold every settled
  row into its own copy of the figures. That already avoided the thing worth
  avoiding — a Postgres aggregate per request — but it still did the same
  arithmetic once per viewer, and it re-rendered every viewer once per
  request.

  Folding here instead changes both:

  * **The work is done once per node**, not once per viewer. Adding a viewer
    costs a subscription, not another copy of the fold.
  * **Render rate is decoupled from request rate.** The fold runs on every
    row; the broadcast is coalesced to `#{250}ms`. At a thousand requests a
    second, viewers get four updates rather than a thousand — and nobody can
    read a thousand. This is the property that matters most, and per-viewer
    folding could not provide it at all.

  The fold itself is O(1) per row: hourly buckets live in a map keyed by
  bucket start and models in a map keyed by `{model, backend}`, and the
  sorted, zero-filled lists a viewer sees are materialized only when a
  snapshot leaves the process — at publish (already coalesced), on a
  `snapshot/1` call, and at reconcile completion.

  ## All three windows, always

  The server maintains every window any page offers — `:hour`, `:day`, `:week`
  and `:month` — simultaneously. It has to: two viewers can be looking at
  different windows, and a server that tracked only "the current window" would
  be back to per-viewer state wearing a different hat.

  ## A note for tests

  This is a named singleton holding in-memory state, so its figures survive a
  SQL-sandbox rollback while the rows behind them do not. Any test asserting
  on overview figures should call `reconcile/0` first, which pins the server
  to that test's database. `flush/0` is the deterministic counterpart for
  asserting on a published fold without waiting out the coalescing interval.

  ## Per node, deliberately

  Every node runs its own copy and folds the same cluster-wide broadcast.
  That is a cache, not a singleton resource, so it needs no leader election
  and no `highlander` — the clustering section of `AGENTS.md` asks that a true
  singleton be raised as a design question first, and this is not one. Nodes
  converge because each reconciles against the same Postgres.

  ## Deltas are fast; the ledger is true

  Folding alone drifts, and a number nobody can check is worse than no number.
  So the reconcile stays: each window is periodically recomputed from Postgres,
  compared against what the deltas built, and any disagreement is published and
  emitted as telemetry rather than silently overwritten. The reconcile also does
  the one thing deltas structurally cannot — expire rows leaving a rolling
  window.

  Two things keep a slow reconcile from taking the fold down with it:

  * **The Postgres reads run in a `Task`.** The GenServer keeps draining tail
    broadcasts while the window queries run; rows folded during the pass are
    buffered and, at completion, either recognized as already inside the read
    (the watermark) or re-folded on top of it. Nothing is lost and nothing is
    counted twice.
  * **The timer is re-armed only after a pass completes** — `Process.send_after`
    from the completion, never `:timer.send_interval` (the same pattern as
    `Ixway.Gateway.KeyCache`). A pass that outlives the interval must not
    queue a second pass behind itself; that is how a periodic job degenerates
    into permanent reconciling.
  """

  use GenServer

  require Logger

  import Ixway.Observe.Coerce, only: [to_integer: 1, beginning_of_hour: 1]

  alias Ixway.Gateway.Refusal
  alias Ixway.Observe
  alias Ixway.Observe.{CostParts, InputTokens, Ledger, Spend}

  # `:month` exists for the spend page, which windows at 30 days. Maintaining a
  # window nobody is watching costs one reconcile pass; making a page compute
  # its own would put it straight back on a per-viewer query.
  @windows [:hour, :day, :week, :month]

  # Long enough to collapse a burst into one render, short enough to read as
  # immediate. Nobody perceives 250ms as lag; everybody perceives a browser
  # re-rendering a thousand times a second.
  @flush_ms 250
  @reconcile_ms 15_000

  @type window :: :hour | :day | :week | :month

  @type snapshot :: %{
          summary: map(),
          hourly: [map()],
          models: [map()],
          keys: [map()],
          identities: [map()],
          live_rows: non_neg_integer(),
          watermark: DateTime.t() | nil,
          from: DateTime.t() | nil,
          drift: map() | nil
        }

  # The fields a tail broadcast can supply, and therefore the only ones this
  # server maintains for the key and user dimensions. `Ixway.Observe.Spend`
  # returns more (errors, baseline coverage, cache reads); folding a figure
  # the broadcast does not carry would leave it correct only until the first
  # request after a reconcile, which is worse than not showing it.
  @sliced_fields [
    :requests,
    :unpriced,
    :cost_usd,
    :saving_usd,
    :input_tokens,
    :output_tokens,
    :total_input_tokens,
    :uncached_input_tokens,
    :cache_write_tokens,
    :input_unknown_rows
  ]

  ## Client API

  @doc "Starts the shared process that refreshes overview figures for dashboard readers."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The PubSub topic carrying computed snapshots for `window`."
  @spec topic(window()) :: String.t()
  def topic(window) when window in @windows, do: "overview:#{window}"

  @doc """
  The current figures for `window`.

  A `call` against in-memory state — no Postgres, which is what lets a
  dashboard mount instantly no matter how large the ledger has grown.
  """
  @spec snapshot(window()) :: snapshot()
  def snapshot(window) when window in @windows do
    GenServer.call(__MODULE__, {:snapshot, window})
  catch
    # A dashboard must not 500 because the aggregator is restarting.
    :exit, _reason -> empty_snapshot()
  end

  @doc "Whether the last reconciliation found a successful client request in the retained ledger."
  @spec successful_client_request?() :: boolean()
  def successful_client_request? do
    GenServer.call(__MODULE__, :successful_client_request?)
  catch
    :exit, _reason -> false
  end

  @doc "Recomputes every window from Postgres now. Used at boot and by tests."
  @spec reconcile() :: :ok
  def reconcile, do: GenServer.call(__MODULE__, :reconcile, 30_000)

  @doc """
  Publishes any pending changes immediately, and says which windows those were.

  Exists so a caller can be *certain* a fold has been published — a test that
  instead waited out the coalescing interval would be asserting on the clock.
  Returning the windows lets a caller assert on the coalescing rule itself
  (only dirty windows are published) rather than on a message failing to
  arrive within some number of milliseconds, which is the same assertion
  wearing a race.
  """
  @spec flush() :: [window()]
  def flush, do: GenServer.call(__MODULE__, :flush)

  @doc "The windows this server tracks."
  @spec windows() :: [window()]
  def windows, do: @windows

  ## Server

  @impl true
  def init(_opts) do
    # The reconcile's reads run in a linked `Task`; trapping exits turns a
    # crashed read into a `:DOWN` this process recovers from (keep the stale
    # figures, re-arm) instead of the aggregator restarting with it.
    Process.flag(:trap_exit, true)

    Phoenix.PubSub.subscribe(Ixway.PubSub, Observe.tail_topic())

    # Both intervals are configurable, and `nil` disables one. That exists for
    # the test environment, where the periodic reconcile is not a feature but
    # an interference: it republishes *every* window against whatever the SQL
    # sandbox currently holds, so any test asserting on folded state has a
    # standing chance of having it recomputed to zero underneath. Tests drive
    # `reconcile/0` explicitly instead. Production keeps both.
    schedule_flush()

    state =
      %{
        windows: Map.new(@windows, &{&1, empty_window()}),
        dirty: MapSet.new(),
        successful_client_request?: false,
        reconcile_task: nil,
        reconcile_basis: nil,
        reconcile_buffer: [],
        reconcile_timer: nil
      }
      |> schedule_reconcile()

    # Boot-time loading is skipped where the caller owns the database
    # connection (the test sandbox), exactly as the gateway's cache warming
    # is. The first reconcile fills it in either way.
    if Application.get_env(:ixway, :warm_caches, true) do
      {:ok, state, {:continue, :reconcile}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:reconcile, state), do: {:noreply, start_reconcile(state)}

  @impl true
  def handle_call({:snapshot, window}, _from, state) do
    {:reply, materialize(Map.fetch!(state.windows, window)), state}
  end

  def handle_call(:successful_client_request?, _from, state),
    do: {:reply, state.successful_client_request?, state}

  def handle_call(:reconcile, _from, state) do
    state = state |> abandon_reconcile() |> reconcile_all()
    Enum.each(@windows, &publish(&1, state))
    {:reply, :ok, %{state | dirty: MapSet.new()}}
  end

  def handle_call(:flush, _from, state) do
    published = Enum.sort(state.dirty)
    Enum.each(published, &publish(&1, state))
    {:reply, published, %{state | dirty: MapSet.new()}}
  end

  @impl true
  def handle_info({:gateway_request, row}, state) do
    {windows, dirty, folded} = fold_row(state, row)
    {:noreply, buffer_folded(%{state | windows: windows, dirty: dirty}, row, folded)}
  end

  # Coalesced: one broadcast per window per flush, however many rows arrived.
  def handle_info(:flush, %{dirty: dirty} = state) do
    Enum.each(dirty, &publish(&1, state))
    schedule_flush()
    {:noreply, %{state | dirty: MapSet.new()}}
  end

  # A pass is already in flight; there is nothing to gain from a second one,
  # and stacking passes is exactly the failure mode the completion-armed timer
  # exists to prevent. The in-flight completion re-arms.
  def handle_info(:reconcile, %{reconcile_task: %Task{}} = state) do
    {:noreply, cancel_reconcile_timer(state)}
  end

  def handle_info(:reconcile, state) do
    {:noreply, state |> cancel_reconcile_timer() |> start_reconcile()}
  end

  # The reconcile task's reply. Postgres reads happened off this process; what
  # remains — reconciling truth with the rows folded while it was read — is
  # pure arithmetic.
  def handle_info({ref, {windows, successful?}}, %{reconcile_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    state =
      %{state | successful_client_request?: successful?}
      |> absorb_results(windows)
      |> finish_reconcile()

    Enum.each(@windows, &publish(&1, state))
    {:noreply, state}
  end

  # The reconcile task died without replying. The stale figures stay up, and
  # re-arming here is what keeps a crash from silencing the reconcile forever.
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{reconcile_task: %Task{ref: ref}} = state
      ) do
    Logger.error("overview reconcile task exited: #{inspect(reason)}")
    {:noreply, finish_reconcile(state)}
  end

  # PubSub delivers everything on the tail topic; the live tail's own messages
  # are not ours to act on. This also swallows `:EXIT` signals from finished
  # reconcile tasks (we trap exits) and the late reply of a task a synchronous
  # `reconcile/0` abandoned.
  def handle_info(_message, state), do: {:noreply, state}

  ## Timers

  defp interval(key, default) do
    :ixway |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end

  defp schedule_flush do
    case interval(:flush_ms, @flush_ms) do
      nil -> :ok
      ms -> Process.send_after(self(), :flush, ms)
    end
  end

  # Process.send_after re-armed from a completed pass, not send_interval — a
  # slow pass must not queue behind itself (the KeyCache sweep's pattern).
  # Cancelling any pending timer first keeps this a single chain no matter
  # which path re-arms.
  defp schedule_reconcile(state) do
    state = cancel_reconcile_timer(state)

    case interval(:reconcile_ms, @reconcile_ms) do
      nil -> state
      ms -> %{state | reconcile_timer: Process.send_after(self(), :reconcile, ms)}
    end
  end

  defp cancel_reconcile_timer(%{reconcile_timer: nil} = state), do: state

  defp cancel_reconcile_timer(%{reconcile_timer: ref} = state) do
    Process.cancel_timer(ref)
    %{state | reconcile_timer: nil}
  end

  ## Publishing

  defp publish(window, state) do
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      topic(window),
      {:overview, window, materialize(Map.fetch!(state.windows, window))}
    )
  end

  # The fold's internal shape is maps (O(1) per row); the published shape is
  # the lists the pages pin. Materialization runs only when a snapshot leaves
  # the process, which the flush already caps.
  defp materialize(window_state) do
    %{
      window_state
      | hourly: materialize_hourly(window_state.hourly),
        models: materialize_models(window_state.models),
        keys: Spend.sort_slices(Map.values(window_state.keys)),
        identities: Spend.sort_slices(Map.values(window_state.identities))
    }
  end

  # Zero-filled and ascending, so the time axis stays linear — a chart that
  # omits idle hours compresses them and makes a quiet night look like
  # continuous traffic.
  defp materialize_hourly(hourly) when map_size(hourly) == 0, do: []

  defp materialize_hourly(hourly) do
    {first, last} = hourly |> Map.keys() |> Enum.min_max()

    for at <- first..last//3600 do
      %{at: DateTime.from_unix!(at), count: Map.get(hourly, at, 0)}
    end
  end

  # Sorted to match `Ledger.by_model/1`, or a folded row would sit somewhere
  # the next reconcile immediately moves it from.
  defp materialize_models(models) do
    models
    |> Map.values()
    |> Enum.sort_by(&{Decimal.to_float(&1.cost_usd || Decimal.new(0)), &1.requests}, :desc)
  end

  ## Reconciling

  defp start_reconcile(state) do
    froms = Map.new(@windows, &{&1, Map.fetch!(state.windows, &1).from})

    previous = state.successful_client_request?

    task =
      Task.async(fn ->
        windows =
          Map.new(@windows, fn window ->
            {window, read_window(window, Map.fetch!(froms, window))}
          end)

        {windows, read_successful_client_request(previous)}
      end)

    %{state | reconcile_task: task, reconcile_basis: state.windows, reconcile_buffer: []}
  end

  defp finish_reconcile(state) do
    schedule_reconcile(%{
      state
      | reconcile_task: nil,
        reconcile_basis: nil,
        reconcile_buffer: []
    })
  end

  defp abandon_reconcile(%{reconcile_task: nil} = state), do: state

  defp abandon_reconcile(%{reconcile_task: task} = state) do
    # A synchronous reconcile supersedes the in-flight pass: its read is older
    # than the one about to run, and applying it afterwards would walk the
    # figures backwards. The ignored task's late reply falls through to the
    # catch-all `handle_info`.
    Task.ignore(task)
    finish_reconcile(state)
  end

  # The synchronous path (boot fallback, `reconcile/0`). No fold can interleave
  # with it, so there is nothing to buffer or absorb.
  defp reconcile_all(state) do
    windows =
      Map.new(@windows, fn window ->
        accumulated = Map.fetch!(state.windows, window)

        case read_window(window, accumulated.from) do
          {:ok, result} -> {window, absorb_truth(window, accumulated, result, [])}
          # A dashboard aggregator must not lose its figures because a query
          # failed. The stale ones stay up and the next reconcile retries.
          :error -> {window, accumulated}
        end
      end)

    %{
      state
      | windows: windows,
        successful_client_request?:
          read_successful_client_request(state.successful_client_request?)
    }
  end

  defp read_successful_client_request(previous) do
    Ledger.successful_client_request?()
  rescue
    exception ->
      Logger.error("overview client request check failed: #{Exception.message(exception)}")
      previous
  end

  # Each window reads its figures off the GenServer during the async pass.
  # Count expiry from the start of the previous window to the new one.
  defp read_window(window, basis_from) do
    from = window_start(window)

    read =
      from
      |> Ledger.snapshot()
      |> Map.put(:keys, Spend.by_dimension(:key, from))
      |> Map.put(:identities, Spend.by_dimension(:identity, from))

    {:ok, %{read: read, expired: expired_between(basis_from, from), from: from}}
  rescue
    exception ->
      Logger.error("overview reconcile failed for #{window}: #{Exception.message(exception)}")
      :error
  end

  defp absorb_results(state, results) do
    buffered = Enum.reverse(state.reconcile_buffer)

    windows =
      Map.new(@windows, fn window ->
        basis = Map.fetch!(state.reconcile_basis, window)
        rows = for {row, folded} <- buffered, window in folded, do: row

        case Map.fetch!(results, window) do
          {:ok, result} -> {window, absorb_truth(window, basis, result, rows)}
          # As in `reconcile_all/1`, but keep the *live* window — it carries
          # folds the basis predates.
          :error -> {window, Map.fetch!(state.windows, window)}
        end
      end)

    %{state | windows: windows, dirty: MapSet.new()}
  end

  # Postgres is the truth; the deltas are the speed. Where they disagree, say
  # so — silently replacing the accumulated figure is what makes drift
  # invisible, and an invisible drift is indistinguishable from a bug in the
  # fold. `rows` are the broadcasts folded while the read ran (empty on the
  # synchronous path, where nothing can interleave).
  defp absorb_truth(window, basis, %{read: read, expired: expired, from: from}, rows) do
    truth = %{
      summary: read.summary,
      hourly: hourly_to_map(read.hourly),
      models: models_to_map(read.models),
      keys: slices_to_map(read.keys),
      identities: slices_to_map(read.identities),
      live_rows: 0,
      watermark: read.watermark,
      from: from,
      drift: nil
    }

    {replay, absorbed} = split_buffered(rows, truth)

    drift = drift_between(basis, truth, expired, absorbed)
    if drift, do: emit_drift(window, drift)

    Enum.reduce(replay, %{truth | drift: drift}, &fold(&2, &1))
  end

  # A row folded while the read ran is either already inside the read — it
  # committed before the watermark, and folding it again would double-count —
  # or newer than it, in which case it must be re-folded on top or the
  # completion silently drops it. The watermark is what tells the two apart;
  # it exists exactly to prevent double-folding.
  defp split_buffered(rows, truth) do
    {absorbed, replay} =
      rows
      |> Enum.filter(&in_window?(&1, truth.from))
      |> Enum.split_with(&already_counted?(&1, truth))

    {replay, length(absorbed)}
  end

  defp hourly_to_map(hourly) do
    Map.new(hourly, fn %{at: at, count: count} -> {DateTime.to_unix(at), count} end)
  end

  defp models_to_map(models), do: Map.new(models, &{{&1.model, &1.backend_id}, &1})

  # Only the fields a broadcast can maintain survive the trip into the fold;
  # see `@sliced_fields`. Keeping the rest would mean rendering a number that
  # is right at reconcile and stale one request later.
  defp slices_to_map(slices) do
    Map.new(slices, fn slice ->
      {slice.value, Map.take(slice, [:value, :label | @sliced_fields])}
    end)
  end

  # One canary, on the request count, and it had to be made *fair* before it
  # meant anything. The first version reported drift constantly on a live
  # deployment for three reasons that were not bugs:
  #
  #   * **Window expiry.** A rolling window sheds its tail between reconciles.
  #     Those rows leaving is the window working, so `expired` is subtracted
  #     from what the fold accumulated before the comparison.
  #   * **In-flight rows.** A row committed just before a reconcile is inside
  #     `truth` while its broadcast is still travelling. The watermark now
  #     stops it being folded on top — that one was not merely a false alarm,
  #     the *displayed figures* were transiently too high. `absorbed` is the
  #     same accounting for the async pass: rows folded while the read ran
  #     that the read already includes are on both sides of the comparison,
  #     so they are added to the basis before it.
  #   * **Cross-query skew.** `summary` and `by_model` are separate statements,
  #     so under traffic their totals differ by a row or two. Comparing them
  #     made the by-model canary fire on its own, permanently.
  #
  # The third is why there is no by-model canary any more. Making one sound
  # needs a consistent snapshot across statements, which cannot be had here
  # (see `Ledger.snapshot/1`), and a canary that cries wolf teaches people to
  # ignore the banner — the same argument `Ixway.Observe.Chain` makes about
  # unverifiable rows. The by-model fold is pinned by tests instead.
  defp drift_between(%{summary: %{requests: nil}}, _truth, _expired, _absorbed), do: nil

  defp drift_between(basis, truth, expired, absorbed) do
    requests =
      to_integer(truth.summary.requests) -
        (to_integer(basis.summary.requests) + absorbed - expired)

    if requests == 0, do: nil, else: %{requests: requests}
  end

  defp expired_between(nil, _to), do: 0

  defp expired_between(from, to) do
    if DateTime.compare(from, to) == :lt, do: Ledger.expired_between(from, to), else: 0
  end

  defp emit_drift(window, drift) do
    :telemetry.execute(
      [:ixway, :observe, :overview_drift],
      %{requests: drift.requests},
      %{window: window}
    )
  end

  ## Folding

  defp fold_row(state, row) do
    Enum.reduce(@windows, {state.windows, state.dirty, []}, fn window, {windows, dirty, folded} ->
      window_state = Map.fetch!(windows, window)

      if foldable?(row, window, window_state) do
        {Map.put(windows, window, fold(window_state, row)), MapSet.put(dirty, window),
         [window | folded]}
      else
        {windows, dirty, folded}
      end
    end)
  end

  # While a reconcile's read runs, remember which rows were folded and into
  # which windows — the completion needs them to reconcile the read with what
  # happened during it. Rows the fold rejected are deliberately not buffered:
  # they are either already inside the figures or outside the window, and
  # replaying them at completion would re-litigate a decision already made.
  defp buffer_folded(state, _row, []), do: state
  defp buffer_folded(%{reconcile_task: nil} = state, _row, _folded), do: state

  defp buffer_folded(state, row, folded) do
    %{state | reconcile_buffer: [{row, folded} | state.reconcile_buffer]}
  end

  defp fold(snapshot, row) do
    %{
      snapshot
      | summary: fold_summary(snapshot.summary, row),
        hourly: fold_hourly(snapshot.hourly, row),
        models: fold_model(snapshot.models, row),
        keys: fold_slice(snapshot.keys, row[:virtual_key_id], row[:key_name], row),
        # The raw claims and frozen occurrence project, encoded exactly as
        # the rollup stores it; the Spend page resolves it to a person at
        # render time through `Ixway.Org`, so a corrected mapping re-labels
        # the folded figures without touching this process.
        identities:
          fold_slice(snapshot.identities, identity_value(row), identity_value(row), row),
        live_rows: snapshot.live_rows + 1
    }
  end

  # Every field mirrors a column in `Ledger.summary/1`; if one is added there
  # it belongs here too, and the reconcile is what tells you it was forgotten.
  defp fold_summary(summary, row) do
    %{
      summary
      | requests: to_integer(summary.requests) + 1,
        errors: to_integer(summary.errors) + count_if(row[:status] != "ok"),
        # A subset of `errors`, decided exactly as the rollups decide it; a
        # broadcast from a node that predates `error` carries none and so
        # counts only as not ok, which the next reconcile corrects.
        refused:
          to_integer(summary.refused) + count_if(Refusal.refused?(row[:status], row[:error])),
        unpriced: to_integer(summary.unpriced) + count_if(row[:unpriced]),
        baseline_unpriced:
          to_integer(summary.baseline_unpriced) + count_if(row[:baseline_unpriced]),
        interrupted: to_integer(summary.interrupted) + count_if(row[:interrupted]),
        cost_usd: add_decimal(summary.cost_usd, row[:cost_usd]),
        saving_usd: add_decimal(summary.saving_usd, row[:saving_usd]),
        input_tokens: add_tokens(summary.input_tokens, row[:input_tokens]),
        output_tokens: add_tokens(summary.output_tokens, row[:output_tokens]),
        cache_read_tokens: add_tokens(summary.cache_read_tokens, row[:cache_read_tokens])
    }
    |> CostParts.add_row(row)
    |> InputTokens.add_row(row)
  end

  # One map update per row. Buckets are keyed by their hour's unix second —
  # integers, so key equality cannot be tripped by a struct's microsecond
  # precision — and gaps left by quiet hours are zero-filled at
  # materialization, not here.
  defp fold_hourly(hourly, row) do
    bucket = row.requested_at |> beginning_of_hour() |> DateTime.to_unix()
    Map.update(hourly, bucket, 1, &(&1 + 1))
  end

  # Grouped on (model x backend), the same key the query groups on — the
  # rule that a deployment is the unit, not a model name. One map update per
  # row; the spend ordering is imposed at materialization.
  defp fold_model(models, row) do
    key = {row[:resolved_model], row[:backend_id]}
    Map.update(models, key, new_model(row), &apply_to_model(&1, row))
  end

  defp apply_to_model(model, row) do
    %{
      model
      | requests: to_integer(model.requests) + 1,
        unpriced: to_integer(model.unpriced) + count_if(row[:unpriced]),
        cost_usd: add_decimal(model.cost_usd, row[:cost_usd]),
        input_tokens: add_tokens(model.input_tokens, row[:input_tokens]),
        output_tokens: add_tokens(model.output_tokens, row[:output_tokens])
    }
    |> CostParts.add_row(row)
    |> InputTokens.add_row(row)
  end

  # Key and user, folded the same way models are. A request that carried
  # neither still lands in both, under the unattributed bucket — that is what
  # keeps these tables summing to the total above them, and it is the same
  # rule `Ixway.Observe.Spend` enforces on the durable side.
  defp fold_slice(slices, value, label, row) do
    Map.update(slices, value, new_slice(value, label, row), &apply_to_slice(&1, row))
  end

  # Keyed the way the reconcile read keys it — `nil` for the all-blank
  # composite — or the fold and the read would hold two unattributed rows.
  defp identity_value(row) do
    case {row[:virtual_key_id], row[:account_uuid], row[:asserted_user], row[:application_name]} do
      {nil, nil, nil, nil} ->
        nil

      {key_id, account, user, app} ->
        Spend.identity_value(row[:project_id], key_id, account, user, app)
    end
  end

  defp new_slice(value, label, row) do
    apply_to_slice(
      %{
        value: value,
        label: label || "unattributed",
        requests: 0,
        unpriced: 0,
        cost_usd: nil,
        saving_usd: nil,
        input_tokens: nil,
        output_tokens: nil
      },
      row
    )
  end

  defp apply_to_slice(slice, row) do
    %{
      slice
      | requests: to_integer(slice.requests) + 1,
        unpriced: to_integer(slice.unpriced) + count_if(row[:unpriced]),
        cost_usd: add_decimal(slice.cost_usd, row[:cost_usd]),
        saving_usd: add_decimal(slice.saving_usd, row[:saving_usd]),
        input_tokens: add_tokens(slice.input_tokens, row[:input_tokens]),
        output_tokens: add_tokens(slice.output_tokens, row[:output_tokens])
    }
    |> CostParts.add_row(row)
    |> InputTokens.add_row(row)
  end

  defp new_model(row) do
    apply_to_model(
      %{
        model: row[:resolved_model],
        backend_id: row[:backend_id],
        requests: 0,
        unpriced: 0,
        cost_usd: nil,
        input_tokens: nil,
        output_tokens: nil
      },
      row
    )
  end

  ## Arithmetic

  defp count_if(true), do: 1
  defp count_if(_falsy), do: 0

  # nil is not zero on either side. An absent total stays absent until
  # something real arrives, and an unpriced row contributes nothing rather
  # than a confident $0.
  defp add_decimal(total, nil), do: total

  defp add_decimal(total, amount) when is_binary(amount) do
    case Decimal.parse(amount) do
      {decimal, ""} -> Decimal.add(total || Decimal.new(0), decimal)
      _unparseable -> total
    end
  end

  defp add_decimal(total, %Decimal{} = amount), do: Decimal.add(total || Decimal.new(0), amount)

  defp add_tokens(total, nil), do: total
  defp add_tokens(total, count) when is_integer(count), do: to_integer(total) + count

  ## Windows

  # Two independent reasons to skip a row, and conflating them was a bug.
  #
  # Out of window is about the *request*: it belongs to a figure this window
  # does not show. Already counted is about the *ledger read*: the row
  # committed before the last snapshot, so it is inside those numbers even
  # though its broadcast arrived afterwards. Folding it again made the figures
  # on screen too high until the next reconcile quietly corrected them.
  defp foldable?(row, window, snapshot) do
    in_window?(row, window_start(window)) and not already_counted?(row, snapshot)
  end

  defp in_window?(%{requested_at: %DateTime{} = at}, from),
    do: DateTime.compare(at, from) != :lt

  defp in_window?(_row, _from), do: false

  defp already_counted?(_row, %{watermark: nil}), do: false

  defp already_counted?(%{inserted_at: %DateTime{} = at}, %{watermark: watermark}),
    do: DateTime.compare(at, watermark) != :gt

  # A broadcast without an insert time predates this field; counting it is the
  # lesser error, since the reconcile corrects an over-count within seconds.
  defp already_counted?(_row, _snapshot), do: false

  @doc "The start of `window`, relative to now."
  @spec window_start(window()) :: DateTime.t()
  def window_start(:hour), do: DateTime.add(DateTime.utc_now(), -3600, :second)
  def window_start(:day), do: DateTime.add(DateTime.utc_now(), -24 * 3600, :second)
  def window_start(:week), do: DateTime.add(DateTime.utc_now(), -7 * 24 * 3600, :second)
  def window_start(:month), do: DateTime.add(DateTime.utc_now(), -30 * 24 * 3600, :second)

  # Everything nil rather than zero: a window that has not loaded yet has not
  # measured nothing, it has measured *nothing yet*, and the difference is the
  # unpriced-is-not-zero rule applied to the dashboard's own state.
  defp empty_window do
    %{
      summary: %{
        requests: nil,
        errors: nil,
        refused: nil,
        unpriced: nil,
        baseline_unpriced: nil,
        interrupted: nil,
        cost_usd: nil,
        saving_usd: nil,
        input_tokens: nil,
        output_tokens: nil,
        cache_read_tokens: nil,
        total_input_tokens: nil,
        uncached_input_tokens: nil,
        cache_write_tokens: nil,
        input_unknown_rows: 0,
        from: nil
      },
      hourly: %{},
      models: %{},
      keys: %{},
      identities: %{},
      live_rows: 0,
      watermark: nil,
      from: nil,
      drift: nil
    }
  end

  defp empty_snapshot, do: materialize(empty_window())
end
