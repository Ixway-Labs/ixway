defmodule IxwayWeb.NewsLive do
  @moduledoc "The signed-in product-news archive and instance operator's publication form."
  use IxwayWeb, :live_view

  alias Ixway.News

  @empty_form %{"title" => "", "summary" => "", "body" => "", "published_at" => ""}

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Notifications")
     |> assign(:schedule_limit, 20)
     |> reset_form()
     |> refresh_archive(IxwayWeb.NewsResolver.resolve_reader(socket))}
  end

  defp reset_form(socket) do
    assign(socket, error: nil, preview: nil, form: to_form(@empty_form, as: :news))
  end

  @impl true
  def handle_event("review_news", %{"news" => attrs}, socket) when is_map(attrs) do
    attrs = Map.take(attrs, Map.keys(@empty_form))
    socket = assign(socket, form: to_form(attrs, as: :news), error: nil, preview: nil)

    case News.preview(socket.assigns.current_scope, attrs) do
      {:ok, entry} ->
        {:noreply, assign(socket, :preview, entry)}

      _ ->
        {:noreply,
         assign(
           socket,
           :error,
           "Check the title, body, publication time and your publishing permission."
         )}
    end
  end

  def handle_event("edit_news", _, socket), do: {:noreply, assign(socket, :preview, nil)}

  def handle_event("publish_news", _, %{assigns: %{preview: %Tayori.Entry{}}} = socket) do
    case News.publish(socket.assigns.current_scope, socket.assigns.form.params) do
      {:ok, entry} ->
        message =
          if Tayori.Entry.status(entry) == :scheduled,
            do: "Update scheduled.",
            else: "Update published."

        {:noreply, socket |> reset_form() |> reload() |> put_flash(:info, message)}

      _ ->
        {:noreply,
         socket |> reload() |> assign(:error, "Could not publish this update. Review it again.")}
    end
  end

  def handle_event("publish_news", _, socket), do: {:noreply, socket}

  def handle_event("cancel_news", %{"id" => id, "time" => time}, socket) when is_binary(time) do
    case News.cancel(socket.assigns.current_scope, id, time) do
      {:ok, _} ->
        {:noreply, socket |> reload() |> put_flash(:info, "Scheduled update cancelled.")}

      _ ->
        {:noreply,
         socket |> reload() |> put_flash(:error, "This update can no longer be cancelled.")}
    end
  end

  def handle_event(
        "reschedule_news",
        %{"entry_id" => id, "expected_time" => expected, "time" => time},
        socket
      ) do
    case News.reschedule(socket.assigns.current_scope, id, expected, time) do
      {:ok, _} ->
        {:noreply, socket |> reload() |> put_flash(:info, "Publication time updated.")}

      _ ->
        {:noreply,
         socket
         |> reload()
         |> put_flash(:error, "Review the current schedule and choose a future time.")}
    end
  end

  def handle_event("more_scheduled", _, socket) do
    {:noreply, socket |> update(:schedule_limit, &(&1 + 20)) |> reload()}
  end

  defp reload(socket), do: refresh_archive(socket, IxwayWeb.NewsResolver.resolve_reader(socket))

  @doc false
  def refresh_archive(socket, reader) do
    scope = socket.assigns.current_scope
    can_publish = News.publishable?(scope)
    limit = Map.get(socket.assigns, :schedule_limit, 20)
    scheduled = if can_publish, do: News.scheduled(scope, limit + 1), else: []
    socket = if can_publish, do: socket, else: reset_form(socket)

    assign(socket,
      entries: if(reader, do: News.inbox(reader, 100), else: []),
      can_publish: can_publish,
      scheduled: Enum.take(scheduled, limit),
      more_scheduled: length(scheduled) > limit
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      active={:news}
    >
      <.header>
        Notifications
      </.header>
      <div id="news-archive-reviews" />
      <ol id="news-archive" class="tayori-news" phx-hook="Tayori" lang="en">
        <li :for={entry <- @entries} id={"news-archive-#{entry.id}"}>
          <Tayori.Components.entry entry={entry} messages={Tayori.Messages.for_locale("en")}>
            <:footer><IxwayWeb.NewsBell.dismiss entry={entry} /></:footer>
          </Tayori.Components.entry>
        </li>
      </ol>
      <p :if={@entries == []} id="news-empty" class="text-muted">You're all caught up!</p>
      <section :if={@can_publish} class="card border border-base-300 bg-base-100 p-5 mt-6">
        <h2 class="font-semibold mb-3">Publish an update</h2>
        <.form :if={!@preview} for={@form} id="publish-news" phx-submit="review_news">
          <.input field={@form[:title]} label="Title" required maxlength="255" />
          <.input field={@form[:summary]} label="Summary" maxlength="500" />
          <.input field={@form[:body]} type="textarea" label="Update (Markdown)" required rows="6" />
          <.input
            field={@form[:published_at]}
            type="datetime-local"
            label="Publish at (UTC); blank publishes now"
          />
          <.button type="submit">Review update</.button>
        </.form>
        <div :if={@preview} id="news-preview" class="space-y-3">
          <Tayori.Components.entry entry={@preview} messages={Tayori.Messages.for_locale("en")} />
          <p>Audience: All signed-in readers</p>
          <p>
            Publish: {if @form.params["published_at"] in [nil, ""],
              do: "Immediately",
              else: IxwayWeb.TimeText.display(@preview.published_at, :minute)}
          </p>
          <.button type="button" phx-click="edit_news">Edit update</.button>
          <.button
            type="button"
            id="confirm-publish-news"
            phx-click="publish_news"
            phx-disable-with="Publishing…"
          >Confirm publication</.button>
        </div>
        <p :if={@error} role="alert" class="text-error">{@error}</p>
      </section>
      <section
        :if={@can_publish and @scheduled != []}
        id="scheduled-news"
        class="card border border-base-300 p-5 mt-4"
      >
        <h2 class="font-semibold">Your scheduled updates</h2>
        <div
          :for={entry <- @scheduled}
          id={"scheduled-news-#{entry.id}"}
          class="border-b border-base-300 py-3"
        >
          <details>
            <summary class="cursor-pointer">
              {Tayori.Entry.translation(entry, "en", ["en"]).title} · {IxwayWeb.TimeText.display(
                entry.published_at,
                :minute
              )}
            </summary>
            <Tayori.Components.entry
              entry={%{entry | translation: Tayori.Entry.translation(entry, "en", ["en"])}}
              messages={Tayori.Messages.for_locale("en")}
            />
            <p>Audience: All signed-in readers</p>
            <form phx-submit="reschedule_news" id={"reschedule-news-#{entry.id}"}>
              <input type="hidden" name="entry_id" value={entry.id} />
              <input
                type="hidden"
                name="expected_time"
                value={DateTime.to_iso8601(entry.published_at)}
              />
              <.input
                id={"schedule-time-#{entry.id}"}
                type="datetime-local"
                name="time"
                value={entry.published_at}
                label="New publication time (UTC)"
                required
              />
              <.button type="submit">Reschedule</.button>
            </form>
            <.button
              type="button"
              phx-click="cancel_news"
              phx-value-id={entry.id}
              phx-value-time={DateTime.to_iso8601(entry.published_at)}
              data-confirm="Cancel this scheduled update before publication?"
            >Cancel scheduled update</.button>
          </details>
        </div>
        <.button :if={@more_scheduled} type="button" phx-click="more_scheduled">Show more</.button>
      </section>
    </Layouts.app>
    """
  end
end
