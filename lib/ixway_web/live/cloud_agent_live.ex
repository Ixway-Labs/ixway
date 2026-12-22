defmodule IxwayWeb.CloudAgentLive do
  @moduledoc "Owner controls for the standalone Grok Build pilot."
  use IxwayWeb, {:live_view, log: false}

  alias Ixway.CloudAgents
  alias Ixway.CloudAgents.Run
  alias IxwayWeb.{AccessPolicy, ScopeLine, Terms, TimeText}

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope
    project_ids = CloudAgents.projects(scope)

    projects =
      for project <- Ixway.Execution.deployment_projects(),
          project.id in project_ids,
          do: {project.name, project.id}

    if connected?(socket), do: Process.send_after(self(), :poll, 3_000)

    {:ok,
     socket
     |> assign(:page_title, "Cloud agent pilot")
     |> assign(:projects, projects)
     |> assign(:submission, Ecto.UUID.generate())
     |> assign(:result, nil)
     |> assign(:progress, nil)
     |> assign(:busy, false)
     |> load()}
  end

  @impl true
  def handle_info(:poll, socket) do
    Process.send_after(self(), :poll, 3_000)
    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("configure", %{"connection" => attrs}, socket) do
    start(socket, fn scope -> CloudAgents.configure(scope, attrs) end)
  end

  def handle_event("rotate", %{"rotation" => %{"credential" => key}}, socket) do
    start(socket, fn scope -> CloudAgents.rotate(scope, key) end)
  end

  def handle_event("revoke", _, socket) do
    socket |> apply_command(&CloudAgents.revoke/1) |> then(&{:noreply, &1})
  end

  def handle_event("submit", %{"run" => attrs}, socket) do
    id = attrs["id"]

    if id == socket.assigns.submission do
      case CloudAgents.submit(socket.assigns.current_scope, id, attrs) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:submission, Ecto.UUID.generate())
           |> put_flash(:info, "Run queued.")
           |> load()}

        {:error, reason} ->
          {:noreply, failed(socket, reason)}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel", %{"id" => id}, socket) do
    socket |> apply_command(&CloudAgents.cancel(&1, id)) |> then(&{:noreply, &1})
  end

  def handle_event("check_run", %{"id" => id}, socket) do
    socket |> apply_command(&CloudAgents.refresh(&1, id)) |> then(&{:noreply, &1})
  end

  def handle_event("result", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    {:noreply, start_async(socket, :result, fn -> CloudAgents.result(scope, id) end)}
  end

  def handle_event("progress", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope
    {:noreply, start_async(socket, :progress, fn -> {id, CloudAgents.progress(scope, id)} end)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:connection, {:ok, {:ok, _}}, socket),
    do: {:noreply, socket |> assign(:busy, false) |> put_flash(:info, "Key verified.") |> load()}

  def handle_async(:connection, {:ok, {:error, reason}}, socket),
    do: {:noreply, failed(assign(socket, :busy, false), reason)}

  def handle_async(:connection, {:exit, _}, socket),
    do: {:noreply, failed(assign(socket, :busy, false), :verification_failed)}

  def handle_async(:result, {:ok, {:ok, value}}, socket),
    do: {:noreply, socket |> assign(:result, value) |> load()}

  def handle_async(:result, _, socket),
    do: {:noreply, socket |> assign(:result, nil) |> failed(:result_unavailable)}

  def handle_async(:progress, {:ok, {id, {:ok, status}}}, socket),
    do: {:noreply, socket |> assign(:progress, {id, status}) |> load()}

  def handle_async(:progress, _, socket),
    do: {:noreply, socket |> assign(:progress, nil) |> failed(:progress_unavailable)}

  defp start(%{assigns: %{busy: true}} = socket, _fun), do: {:noreply, socket}

  defp start(socket, fun) do
    scope = socket.assigns.current_scope
    {:noreply, socket |> assign(:busy, true) |> start_async(:connection, fn -> fun.(scope) end)}
  end

  defp apply_command(socket, fun) do
    case fun.(socket.assigns.current_scope) do
      {:ok, _} -> socket |> assign(:result, nil) |> load()
      {:error, reason} -> failed(socket, reason)
    end
  end

  defp load(socket) do
    scope = socket.assigns.current_scope

    case CloudAgents.view(scope) do
      {:ok, connection, runs} ->
        result =
          if connection && connection.connected &&
               Ixway.Access.allowed?(scope, :content_read, connection.project_id),
             do: socket.assigns.result

        socket
        |> assign(:connection, connection)
        |> assign(:active_run?, Enum.any?(runs, &(not CloudAgents.terminal?(&1.state))))
        |> assign(:run_count, length(runs))
        |> assign(:read_at, DateTime.utc_now())
        |> assign(:result, result)
        |> stream(:runs, runs, reset: true)

      {:error, :forbidden} ->
        {path, message} = AccessPolicy.denial_response(__MODULE__, scope)
        socket |> assign(:result, nil) |> put_flash(:error, message) |> redirect(to: path)
    end
  end

  defp failed(socket, reason), do: put_flash(socket, :error, message(reason))

  defp message(:verification_failed),
    do: "Check the user key, the model ID, and the repository's access in Grok Build."

  defp message(:connection_busy_or_revoked),
    do: "An earlier run still needs confirmation, or the key has been revoked."

  defp message(:result_unavailable), do: "The run result is unavailable."
  defp message(:progress_unavailable), do: "No new live update. Checking the stored run status."
  defp message(_), do: "The cloud agent request was refused. Check the form and your access."

  # The run's stored state, named in the shared job vocabulary: a finished run
  # is a completed one, and one the provider never confirmed is interrupted.
  defp run_status("finished"), do: "completed"
  defp run_status("unknown"), do: "interrupted"
  defp run_status(state), do: state

  # The provider's live status word, through the same states a stored run has.
  defp live_status(status), do: status |> Run.state_for() |> run_status()

  defp reason_text("credential_revoked"), do: "The key was revoked."
  defp reason_text("credential_unavailable"), do: "The key could not be read."
  defp reason_text("provider_refused"), do: "Grok Build refused the run."
  defp reason_text("authority_changed"), do: "Your access changed before the run started."
  defp reason_text("local_transport"), do: "Ixway could not reach Grok Build."

  defp reason_text("remote_unconfirmed"),
    do: "Grok Build did not confirm the run. Check it there directly."

  defp reason_text(reason), do: Terms.humanize(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:my_jobs}
    >
      <.page_heading
        title="Cloud agent pilot"
        scope={ScopeLine.read(nil, {@run_count, "run"}, @read_at)}
      />
      <div class="mt-5 max-w-3xl space-y-5">
        <.panel :if={!@connection} title="Connect a Grok Build account">
          <.form
            :let={f}
            for={to_form(%{}, as: :connection)}
            id="cloud-agent-connection"
            phx-submit="configure"
            class="mt-4 space-y-3"
          >
            <.input
              field={f[:project_id]}
              type="select"
              label="Ixway project"
              options={@projects}
              prompt="Choose a project"
              required
            />
            <.input field={f[:repository]} type="url" label="Disposable GitHub repository" required />
            <.input field={f[:starting_ref]} label="Starting commit SHA" maxlength="40" required />
            <.input field={f[:model]} label="Grok Build model ID" maxlength="100" required />
            <.input
              field={f[:credential]}
              type="password"
              label="User API key"
              autocomplete="off"
              maxlength="1024"
              required
            />
            <.input
              field={f[:approved]}
              type="checkbox"
              label="I own this key and approve Grok Build access to this repository."
            />
            <button class="btn btn-primary" disabled={@busy} phx-disable-with="Verifying…">
              Verify and connect
            </button>
          </.form>
        </.panel>
        <.panel :if={@connection} title="Sandbox repository">
          <p class="mt-2 break-all font-mono">{@connection.repository}</p>
          <p class="mt-1 break-all text-sm text-muted">
            {@connection.model} · {@connection.starting_ref}
          </p>
          <p :if={!@connection.connected} class="mt-3 text-sm">
            Key revoked. Stop any unconfirmed run directly in Grok Build.
          </p>
          <details class="mt-3">
            <summary>Manage user API key</summary>
            <.form
              :let={f}
              for={to_form(%{}, as: :rotation)}
              id="cloud-agent-rotation"
              phx-submit="rotate"
              class="mt-3 space-y-3"
            >
              <.input
                field={f[:credential]}
                type="password"
                label="Replacement user API key"
                autocomplete="off"
                maxlength="1024"
                required
              />
              <button class="btn" disabled={@busy} phx-disable-with="Verifying…">Verify key</button>
              <button
                :if={@connection.connected}
                class="btn"
                type="button"
                phx-click="revoke"
                data-confirm="Revoke the Ixway copy? An active run may need to be stopped in Grok Build."
              >
                Revoke Ixway access
              </button>
            </.form>
          </details>
          <.form
            :let={f}
            :if={@connection.connected && !@active_run?}
            for={to_form(%{}, as: :run)}
            id={"cloud-agent-submit-#{@submission}"}
            phx-submit="submit"
            class="mt-4 space-y-3"
          >
            <.input field={f[:id]} type="hidden" value={@submission} />
            <.input field={f[:prompt]} type="textarea" label="Task" maxlength="8000" required />
            <.input
              field={f[:approved]}
              type="checkbox"
              label="I authorize this run to spend from my plan and write to a generated branch."
            />
            <button class="btn btn-primary" phx-disable-with="Queuing…">Queue cloud run</button>
          </.form>
        </.panel>
        <.panel :if={@connection} title="Runs" id="cloud-agent-runs-panel">
          <div id="cloud-agent-runs" phx-update="stream" class="divide-y divide-base-300">
            <p id="cloud-agent-empty" class="hidden py-3 text-sm text-muted only:block">
              No runs yet.
            </p>
            <article :for={{dom_id, run} <- @streams.runs} id={dom_id} class="space-y-2 py-3">
              <p class="flex flex-wrap items-center gap-2">
                <.status_badge status={run_status(run.state)} kind={:job} />
                <span class="text-sm text-muted">
                  Queued {TimeText.display(run.inserted_at, :short)}
                </span>
              </p>
              <p class="break-all font-mono text-sm text-muted">{run.run_id || run.id}</p>
              <p
                :if={
                  match?({id, _} when id == run.id, @progress) && !CloudAgents.terminal?(run.state)
                }
                class="text-sm"
              >
                Live status <.status_badge status={live_status(elem(@progress, 1))} kind={:job} />
              </p>
              <p :if={run.reason} class="text-sm text-muted">
                {reason_text(run.reason)}
              </p>
              <p :if={run.cancel_requested_at && !CloudAgents.terminal?(run.state)} class="text-sm">
                Cancellation requested.
              </p>
              <p class="text-sm">
                Tokens
                <.token_count
                  count={run.usage && run.usage["totalTokens"]}
                  pending={!CloudAgents.terminal?(run.state)}
                /> · Billed cost
                <span
                  class="text-base-content/30"
                  title="Cloud agent runs report no billed cost; the gateway does not price them."
                >
                  —
                </span>
              </p>
              <div :if={@connection.connected} class="flex flex-wrap gap-2">
                <button
                  :if={!CloudAgents.terminal?(run.state)}
                  class="btn btn-sm"
                  phx-click="cancel"
                  phx-value-id={run.id}
                >Cancel run</button>
                <button
                  :if={!run.usage}
                  class="btn btn-sm"
                  phx-click="check_run"
                  phx-value-id={run.id}
                >Check status and usage</button>
                <button
                  :if={run.run_id && !CloudAgents.terminal?(run.state)}
                  class="btn btn-sm"
                  phx-click="progress"
                  phx-value-id={run.id}
                >Read live status</button>
                <button
                  :if={run.run_id && CloudAgents.terminal?(run.state)}
                  class="btn btn-sm"
                  phx-click="result"
                  phx-value-id={run.id}
                >Read result</button>
              </div>
            </article>
          </div>
          <pre :if={@result} class="mt-3 whitespace-pre-wrap break-words text-sm">{@result}</pre>
        </.panel>
      </div>
    </Layouts.app>
    """
  end
end
