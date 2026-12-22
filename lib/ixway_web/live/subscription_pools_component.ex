defmodule IxwayWeb.SubscriptionPoolsComponent do
  @moduledoc "Subscription quota status and explicit observation refresh on Fleet Backends."
  use IxwayWeb, :live_component
  alias Ixway.Gateway.Registry
  alias Ixway.Subscriptions
  alias IxwayWeb.Charts
  alias IxwayWeb.TimeText

  @impl true
  def mount(socket), do: {:ok, assign(socket, busy: nil, message: nil)}
  @impl true
  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> load()}
  defp load(socket), do: assign(socket, :subscriptions, Subscriptions.list())

  defp authorized_handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  defp authorized_handle_event("poll", %{"backend" => id}, socket) do
    case Registry.backend(id) do
      {:ok, backend} ->
        caller = socket.assigns.current_scope

        socket
        |> assign(:busy, id)
        |> IxwayWeb.ComponentAccess.start_async(:poll, :operator_manage, fn ->
          Subscriptions.Poller.poll_checked(caller, backend)
        end)

      _ ->
        {:noreply, load(socket)}
    end
  end

  defp authorized_handle_event("observe", %{"observation" => params}, socket) do
    result =
      with {:ok, body} <- Jason.decode(params["body"]),
           do: Subscriptions.observe(params["backend"], body, params["identity"])

    socket = assign(socket, :message, message(result))

    case result do
      {:ok, _} -> IxwayWeb.ComponentAccess.after_command(socket, &reload/1)
      _ -> {:noreply, socket}
    end
  end

  defp reload(socket), do: {:noreply, load(socket)}

  defp authorized_handle_async(:poll, {:ok, result}, socket),
    do: {:noreply, socket |> assign(busy: nil, message: message(result)) |> load()}

  defp authorized_handle_async(:poll, {:exit, _}, socket),
    do:
      {:noreply,
       assign(socket,
         busy: nil,
         message: "Quota refresh unavailable. Check the provider connection."
       )}

  # The account reports what is left; the meter shows what is used.
  defp used_percent(remaining) when is_number(remaining), do: 100 - remaining
  defp used_percent(_remaining), do: nil

  defp reset_text(at) when is_integer(at),
    do: at |> DateTime.from_unix!() |> TimeText.display(:minute)

  defp reset_text(_at), do: "—"

  defp message({:ok, _}), do: "Quota observation saved."

  defp message(_),
    do: "No new valid observation saved. Check the source, observation time and connection."

  @impl true
  def render(assigns) do
    ~H"""
    <section
      hidden={@subscriptions == []}
      id={@id}
      class="rounded-box border border-base-300 bg-base-100 p-4 space-y-3"
    >
      <div class="flex items-center justify-between">
        <h2 class="font-semibold">Subscription Allowances</h2>
        <button
          id="refresh-subscription-view"
          phx-click="refresh"
          phx-target={@myself}
          class="btn btn-ghost btn-sm"
        >Refresh view</button>
      </div>
      <p class="text-sm text-base-content/65">
        Each account has its own allowance. Choose round robin or most quota remaining in a <.link
          navigate={IxwayWeb.Configure.tab_path("routing", "profiles")}
          class="link"
        >routing profile</.link>.
        <.link
          href={Ixway.Docs.url("providers-and-models#subscription-pools")}
          target="_blank"
          class="link"
        >
          Subscription pools
        </.link>
      </p>
      <p :if={@message} role="status" class="text-sm">{@message}</p>
      <article
        :for={account <- @subscriptions}
        id={"subscription-#{account["backend"]}"}
        class="rounded-box bg-base-200 p-3 space-y-2"
      >
        <div class="flex flex-wrap justify-between gap-2">
          <strong>{account["backend"]}</strong>
          <span class={["badge", if(account["available"], do: "badge-success", else: "badge-warning")]}>{if account[
                                                                                                              "available"
                                                                                                            ],
                                                                                                            do:
                                                                                                              "Available",
                                                                                                            else:
                                                                                                              "Unavailable"}</span>
        </div>
        <Charts.meter
          id={"subscription-#{account["backend"]}-quota"}
          label="Account quota"
          unit={:percent}
          value={used_percent(account["remaining_percent"])}
          size={:compact}
        />
        <p class="text-sm">Source: {account["source"]}</p>
        <ul class="text-xs space-y-2">
          <li :for={{window, index} <- Enum.with_index(account["windows"])}>
            <Charts.meter
              id={"subscription-#{account["backend"]}-window-#{index}"}
              label={window["name"]}
              unit={:percent}
              value={window["used_percent"]}
              size={:compact}
            />
            <span class="text-base-content/65">
              Reset: {reset_text(window["reset_at"])}
            </span>
          </li>
        </ul>
        <button
          :if={account["policy"]["adapter"] != "push"}
          phx-click="poll"
          phx-value-backend={account["backend"]}
          phx-target={@myself}
          disabled={@busy != nil}
          class="btn btn-outline btn-xs"
        >{if @busy == account["backend"], do: "Refreshing…", else: "Refresh provider quota"}</button>
        <details>
          <summary class="cursor-pointer text-xs">Submit an observed quota snapshot</summary>
          <p class="my-2 text-xs text-base-content/65">
            Submit the normalized observation from your provider or collector. It must include observed_at (Unix seconds), source and windows. Observations expire after two minutes.
          </p>
          <.form
            for={to_form(%{}, as: :observation)}
            id={"quota-observation-#{account["backend"]}"}
            phx-submit="observe"
            phx-target={@myself}
          >
            <.input type="hidden" name="observation[backend]" value={account["backend"]} />
            <.input type="hidden" name="observation[identity]" value={account["identity"]} />
            <.input
              type="textarea"
              name="observation[body]"
              value=""
              label="Quota observation JSON"
              required
            />
            <.button>Save observation</.button>
          </.form>
        </details>
      </article>
    </section>
    """
  end

  @impl true
  def handle_event(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_event(name, params, socket)
    end)
  end

  @impl true
  def handle_async(name, params, socket) do
    IxwayWeb.ComponentAccess.event(__MODULE__, name, socket, fn socket ->
      authorized_handle_async(name, params, socket)
    end)
  end
end
