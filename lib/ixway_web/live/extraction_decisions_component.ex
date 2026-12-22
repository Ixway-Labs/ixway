defmodule IxwayWeb.ExtractionDecisionsComponent do
  @moduledoc """
  Settings › Intelligence: where categories come from (`extract.decisions`),
  the labeling model or a System One connection, and the recent System One
  classifications.

  Every edit stages the policy in the page's review draft
  (`IxwayWeb.Configure.CategoriesChange`) and the review bar saves it. A live
  component cannot hold the frame's draft, so it sends the change to the
  Configure LiveView (`{:configure_stage, change}`, `{:configure_unstage,
  key}`). Mounted with `staged` (the page's draft), it shows what is staged;
  without it, it shows what it staged itself until the stored policy catches
  up.
  """
  use IxwayWeb, :live_component
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{DecisionConfig, Decisions}
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.{Config, Judgment}
  alias IxwayWeb.Configure.CategoriesChange

  @key "intelligence:categories"

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, pending: nil, invalid: nil, error: nil, message: nil, revision: nil)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    stored = CategoriesChange.stored()
    revision = Settings.revision(Decisions.setting())

    saved? =
      socket.assigns.revision not in [nil, revision] and socket.assigns.pending == stored

    pending =
      case assigns[:staged] do
        %{} = staged -> staged_policy(staged)
        nil -> if socket.assigns.pending == stored, do: nil, else: socket.assigns.pending
      end

    socket =
      if saved?,
        do:
          assign(socket,
            message: "Saved. Applies to future labeling jobs; existing labels stay."
          ),
        else: socket

    {:ok, socket |> assign(stored: stored, revision: revision, pending: pending) |> load()}
  end

  # What is stored now, for an edit: the component is updated only when the
  # page's draft changes, so a save made elsewhere reaches it here.
  defp refresh(socket),
    do:
      assign(socket,
        stored: CategoriesChange.stored(),
        revision: Settings.revision(Decisions.setting())
      )

  defp staged_policy(%{@key => %{payload: %{"policy" => policy}}}), do: policy
  defp staged_policy(_draft), do: nil

  defp load(socket) do
    profiles =
      Config.profiles()
      |> Enum.filter(fn {_name, p} -> p["enabled"] end)
      |> Enum.map(fn {name, p} -> {"#{name} · #{p["model"]}", name} end)
      |> Enum.sort()

    projects = Access.projects(socket.assigns.current_scope, :people_read)

    rows =
      Repo.all(
        from j in Judgment,
          where: j.source == "extraction" and j.project_id in ^projects,
          order_by: [desc: j.inserted_at],
          limit: 20
      )

    assign(socket,
      policy: socket.assigns.invalid || socket.assigns.pending || socket.assigns.stored,
      profiles: profiles,
      keys: CategoriesChange.client_keys(),
      rows: rows,
      can_manage: Access.allowed?(socket.assigns.current_scope, :configure_intelligence),
      labeling_on: Extract.configured_backend() != :off
    )
  end

  @impl true
  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn current ->
      {:noreply, edit(name, params, refresh(current))}
    end)
  end

  defp edit("stage_categories", %{"categories" => params}, socket),
    do: socket.assigns.policy |> Map.merge(fields(params)) |> stage(socket)

  # A new round is one past what is stored, however often it is pressed.
  defp edit("retry_categories", _params, socket) do
    epoch = DecisionConfig.retry(socket.assigns.stored)["epoch"]
    socket.assigns.policy |> Map.put("epoch", epoch) |> stage(socket)
  end

  defp fields(params) do
    Enum.reduce(params, %{}, fn
      {"source", source}, acc -> Map.put(acc, "enabled", source == "system_one")
      {"profile", profile}, acc -> Map.put(acc, "profile", blank(profile))
      {"limit", limit}, acc -> Map.put(acc, "scope", if(limit == "true", do: "keys", else: "all"))
      {"key_ids", ids}, acc -> Map.put(acc, "key_ids", List.wrap(ids) -- [""])
      _other, acc -> acc
    end)
  end

  # Staged when it is a valid policy that differs from what is stored;
  # unstaged when edited back. An invalid edit stays on the form, unstaged.
  defp stage(policy, socket) do
    with {:ok, policy} <- DecisionConfig.validate(policy),
         :ok <- CategoriesChange.ready(policy) do
      stored? = policy == socket.assigns.stored

      if stored?,
        do: send(self(), {:configure_unstage, @key}),
        else:
          send(
            self(),
            {:configure_stage,
             %{
               key: @key,
               object: CategoriesChange,
               payload: %{"policy" => policy},
               revision: socket.assigns.revision
             }}
          )

      socket
      |> assign(pending: if(stored?, do: nil, else: policy), invalid: nil, error: nil)
      |> assign(message: nil)
      |> load()
    else
      {:error, sentence} ->
        send(self(), {:configure_unstage, @key})

        socket
        |> assign(pending: nil, invalid: policy, error: shown_error(policy, sentence))
        |> assign(message: nil)
        |> load()
    end
  end

  # Choosing System One before a connection is a step, not a mistake: the
  # picker's prompt says what is next.
  defp shown_error(%{"enabled" => true, "profile" => nil}, _sentence), do: nil
  defp shown_error(_policy, sentence), do: sentence

  defp blank(""), do: nil
  defp blank(value), do: value

  defp system_one?(policy), do: policy["enabled"] == true
  defp limited?(policy), do: DecisionConfig.scope(policy) == "keys"
  defp retry_staged?(policy, stored), do: policy["epoch"] != stored["epoch"]

  defp scope_word("extraction_session"), do: "Session"
  defp scope_word(_turn), do: "Turn"

  defp status(%{verdict: "ready"} = row) do
    if Enum.any?(row.answers, &uncertain?/1), do: "Partly uncertain", else: "Classified"
  end

  defp status(%{verdict: "error", reason: reason}), do: with_reason("Failed", reason)
  defp status(%{verdict: "excluded", reason: reason}), do: with_reason("Skipped", reason)
  defp status(_pending), do: "Pending"

  defp with_reason(word, nil), do: word
  defp with_reason(word, reason), do: "#{word} · #{String.replace(reason, "_", " ")}"

  defp uncertain?({_axis, %{"choice" => "__insufficient__"}}), do: true
  defp uncertain?(_answer), do: false

  defp categories(%{verdict: "ready", answers: answers}) do
    answers
    |> Enum.sort()
    |> Enum.map_join(" · ", fn
      {axis, %{"choice" => "__insufficient__"}} -> "#{axis} —"
      {axis, %{"choice" => choice}} -> "#{axis} #{choice}"
      {axis, _unreadable} -> "#{axis} —"
    end)
  end

  defp categories(_row), do: "Labeling model's kept"

  defp tokens(%{usage: %{"input_tokens" => input, "output_tokens" => output}}),
    do: "#{IxwayWeb.Metric.delimit(input)} in · #{IxwayWeb.Metric.delimit(output)} out"

  defp tokens(_row), do: "—"

  defp total_tokens(%{usage: %{"input_tokens" => input, "output_tokens" => output}})
       when is_integer(input) and is_integer(output),
       do: input + output

  defp total_tokens(_row), do: nil

  defp cost_href(%{judge_request_id: nil}, _via), do: nil
  defp cost_href(row, via), do: IxwayWeb.Drill.to({:request, row.judge_request_id}, %{via: via})

  defp source_href(%{request_id: nil}, _via), do: nil
  defp source_href(row, via), do: IxwayWeb.Drill.to({:request, row.request_id}, %{via: via})

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :via, assigns[:via])

    ~H"""
    <section id="categories-panel" class="rounded-box border border-base-300 p-4 space-y-4">
      <div>
        <h2 class="text-base font-semibold">Category Source</h2>
        <p class="text-sm text-base-content/70">
          Turns get an activity and domain; sessions also an archetype and outcome.
          System One assigns them more consistently than the labeling model.
          <.link href={Ixway.Docs.url("intelligence#categorical-trial")} target="_blank" class="link">
            How categories work
          </.link>
        </p>
      </div>
      <.form
        for={to_form(%{}, as: :categories)}
        id="categories-form"
        phx-change="stage_categories"
        phx-target={@myself}
      >
        <fieldset disabled={!@can_manage} class="min-w-0 space-y-3">
          <div class="fieldset ix-field mb-2">
            <span id="categories-source-label" class="label ix-label mb-1">
              Categories come from
            </span>
            <Controls.segmented
              id="categories-source"
              name="categories[source]"
              value={if system_one?(@policy), do: "system_one", else: "labeling"}
              options={[{"Labeling model", "labeling"}, {"System One", "system_one"}]}
              disabled={!@can_manage}
              aria-labelledby="categories-source-label"
            />
          </div>
          <div :if={system_one?(@policy)} class="space-y-3">
            <p :if={@profiles == []} id="categories-no-connection" class="text-sm">
              No System One connection yet.
              <.link
                navigate={IxwayWeb.Configure.tab_path("routing", "judges") <> "#system-one-setup"}
                class="link"
              >
                Set one up in Routing › Judges
              </.link>
            </p>
            <Controls.field_picker
              :if={@profiles != []}
              id="categories-connection"
              name="categories[profile]"
              value={@policy["profile"]}
              label="System One connection"
              prompt="Choose a connection"
              options={@profiles}
            />
            <p :if={@profiles != []} class="text-xs text-base-content/65">
              Each labeled turn and session makes one paid call to it. Summaries stay on the labeling model.
            </p>
            <p :if={!@labeling_on} id="categories-labeling-off" class="text-xs text-base-content/65">
              Labeling is off, so nothing is classified until a labeling backend is set.
            </p>
            <details :if={@profiles != []} id="categories-limit" open={limited?(@policy)}>
              <summary class="cursor-pointer text-sm">Limit to specific keys</summary>
              <div class="mt-2 space-y-2">
                <Controls.toggle
                  id="categories-limit-toggle"
                  name="categories[limit]"
                  checked={limited?(@policy)}
                  disabled={!@can_manage}
                  label="Only the keys below"
                />
                <%!-- An empty list must still post, or clearing every key keeps the old ones. --%>
                <input type="hidden" name="categories[key_ids][]" value="" />
                <Controls.field_picker
                  id="categories-keys"
                  name="categories[key_ids]"
                  value={List.wrap(@policy["key_ids"])}
                  label="Client keys"
                  prompt="Select client keys"
                  options={@keys}
                  multiple
                />
              </div>
            </details>
          </div>
        </fieldset>
      </.form>
      <div :if={system_one?(@stored)} class="flex flex-wrap items-center gap-2">
        <button
          id="categories-retry"
          type="button"
          class="btn btn-outline btn-sm"
          phx-click="retry_categories"
          phx-target={@myself}
          disabled={!@can_manage or retry_staged?(@policy, @stored)}
        >
          Start a new classification round
        </button>
        <span class="text-xs text-base-content/65">
          Labeling jobs from then on classify every covered item again instead of reusing earlier answers. Nothing re-runs by itself.
        </span>
      </div>
      <p :if={@error} id="categories-error" class="text-sm text-error">{@error}</p>
      <p :if={@message} id="categories-message" class="text-sm">{@message}</p>
      <details :if={@rows != []} id="categories-evidence">
        <summary class="cursor-pointer text-sm">Recent classifications ({length(@rows)})</summary>
        <div class="mt-2">
          <.live_component
            module={IxwayWeb.DataTable}
            id="categories-rows"
            rows={@rows}
            row_id={& &1.id}
            row_drill={&cost_href(&1, @via)}
          >
            <:col
              :let={row}
              label="Model"
              field={:model}
              sort={&(&1.returned_model || &1.requested_model)}
              class="is-mono"
            >
              <span id={"categories-row-#{row.id}"}>
                {row.returned_model || row.requested_model}
              </span>
            </:col>
            <:col :let={row} label="Scope" field={:scope} sort={&scope_word(&1.purpose)}>
              {scope_word(row.purpose)}
            </:col>
            <:col :let={row} label="Status" field={:status} sort={&status/1}>{status(row)}</:col>
            <:col :let={row} label="Latency" sort={:latency_ms} align="right" class="is-num">
              {IxwayWeb.DurationText.format(row.latency_ms)}
            </:col>
            <:col
              :let={row}
              label="Tokens"
              field={:tokens}
              sort={&total_tokens/1}
              align="right"
              class="is-num"
            >
              {tokens(row)}
            </:col>
            <:col :let={row} label="Categories" width={280}>
              <span title={categories(row)}>{categories(row)}</span>
            </:col>
            <:col :let={row} label="Actions" align="right" width={72}>
              <Controls.row_menu
                id={"categories-row-#{row.id}-menu"}
                label={"Actions for classification #{String.slice(row.id, 0, 8)}"}
              >
                <:item
                  label="Inspect cost"
                  icon="hero-magnifying-glass"
                  navigate={cost_href(row, @via)}
                  disabled={!cost_href(row, @via)}
                />
                <:item
                  label="Open labeled request"
                  icon="hero-arrow-right"
                  navigate={source_href(row, @via)}
                  disabled={!source_href(row, @via)}
                />
              </Controls.row_menu>
            </:col>
          </.live_component>
        </div>
      </details>
    </section>
    """
  end
end
