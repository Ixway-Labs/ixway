defmodule IxwayWeb.DocsLive do
  @moduledoc """
  The configuration guide, served in the app (`/docs`, `/docs/<page>`) from
  `Ixway.Docs`, so a reader gets the docs that match the running version.

  Admitted like `/api-docs`: any signed-in account. A section's anchor is its
  id, so `/docs/<page>#<id>` lands on it. On a managed install the
  `:::standalone` blocks are dropped. `/docs/settings-reference` renders its
  page's prose and then the generated table (`Ixway.Docs.SettingsReference`),
  which shows declared defaults, never this installation's values.
  """

  use IxwayWeb, :live_view

  alias Ixway.Docs
  alias Ixway.Docs.SettingsReference
  alias IxwayWeb.Markdown
  alias IxwayWeb.SettingsReferenceText, as: Text

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:managed, Ixway.ManagedPolicy.managed?())}
  end

  @impl true
  def handle_params(%{"page" => slug}, _uri, socket) do
    case Docs.page(slug) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "No docs page is named #{slug}.")
         |> push_navigate(to: ~p"/docs")}

      page ->
        {:noreply,
         socket
         |> assign(:page_title, page.title)
         |> assign(:page, page)
         |> assign(:blocks, Markdown.parse(page.body))
         |> assign(:reference, if(slug == "settings-reference", do: SettingsReference.rows()))}
    end
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :home}} = socket),
    do: {:noreply, assign(socket, page_title: "Docs", page: nil)}

  def handle_params(_params, _uri, socket),
    do: {:noreply, socket |> assign(:page_title, "Ixway Documentation") |> assign(:page, nil)}

  @impl true
  def render(%{live_action: :home} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:docs}
    >
      <.page_heading title="Docs" />
      <nav aria-label="Documentation" class="grid max-w-4xl gap-3 sm:grid-cols-2">
        <.link
          :for={
            {title, href, icon, detail} <- [
              {"Ixway Documentation", ~p"/docs/ixway", "hero-book-open",
               "Configuration guides for this installation."},
              {"API Documentation", ~p"/api-docs", "hero-code-bracket",
               "Endpoints, schemas, and downloadable API contracts."}
            ]
          }
          navigate={href}
          class="flex items-start gap-3 rounded-box border border-base-300 bg-base-100 p-5 hover:border-primary"
        >
          <.icon name={icon} class="size-5 shrink-0 text-primary-text" />
          <span><strong class="block">{title}</strong><span class="text-sm text-muted">{detail}</span></span>
        </.link>
      </nav>
    </Layouts.app>
    """
  end

  def render(%{page: nil} = assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:docs}
    >
      <.page_heading
        title="Ixway Documentation"
        scope={"Configuration guide · #{Docs.version()}"}
      />

      <div id="docs-pages" class="grid max-w-5xl items-start gap-4 md:grid-cols-2">
        <.panel :for={{title, pages} <- Docs.guide_groups()} title={title}>
          <ul class="grid gap-3 px-4 pb-4 text-sm">
            <li :for={page <- pages} id={"docs-page-#{page.slug}"} class="min-w-0">
              <.link navigate={Docs.url(page.slug)} class="link link-primary font-medium">
                {page.title}
              </.link>
              <p class="text-xs text-muted">{sections_label(page)}</p>
            </li>
          </ul>
        </.panel>
      </div>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:docs}
    >
      <.page_heading title={@page.title} scope={"Configuration guide · #{sections_label(@page)}"}>
        <:aside>
          <.link navigate={~p"/docs/ixway"} class="btn btn-ghost btn-xs">All guides</.link>
        </:aside>
      </.page_heading>

      <div class="min-w-0 max-w-6xl space-y-5">
        <.toc page={@page} />

        <.panel>
          <article
            id="docs-article"
            class={[
              "flex min-w-0 flex-col gap-3 p-5 text-sm leading-relaxed",
              "[&_p]:max-w-prose [&_[id]]:scroll-mt-20",
              "[&_h2]:mt-4 [&_h2]:text-lg [&_h3]:mt-2 [&_h3]:text-base",
              "[&_.ix-diagram]:-mx-5"
            ]}
          >
            <Markdown.content blocks={@blocks} managed={@managed} diagrams={@page.diagrams} />
          </article>
        </.panel>

        <.reference :if={@reference} rows={@reference} managed={@managed} />
      </div>
    </Layouts.app>
    """
  end

  # The page's `##` sections, as links to their anchors, for a page long
  # enough to need them. A `<details>` so a phone reader can fold it away;
  # it keeps the reader's choice across pages (ADR-0174).
  attr :page, :map, required: true

  defp toc(assigns) do
    assigns = assign(assigns, :sections, Enum.filter(assigns.page.sections, &(&1.level == 2)))

    ~H"""
    <details :if={length(@sections) >= 3} id="docs-toc" class="ix-group" open>
      <summary>
        <span class="ix-group-title">On this page</span>
        <span class="text-xs text-muted">{length(@sections)} sections</span>
      </summary>
      <nav aria-label="On this page" class="px-4 pb-4">
        <ol class="gap-x-6 text-sm sm:columns-2 xl:columns-3">
          <li :for={section <- @sections} class="break-inside-avoid py-0.5">
            <a href={"#" <> section.anchor} class="link link-hover">{section.title}</a>
          </li>
        </ol>
      </nav>
    </details>
    """
  end

  attr :rows, :list, required: true
  attr :managed, :boolean, required: true

  defp reference(assigns) do
    ~H"""
    <.panel title="Every setting" subtitle={"#{length(@rows)} settings · by key"}>
      <div class="overflow-x-auto">
        <%!-- sort: none — reference material, ordered by key --%>
        <%!-- drill: none — reference material; a setting's row is its anchor, not an entity page --%>
        <table id="settings-reference" class="table table-sm [&_td]:align-top">
          <thead>
            <tr>
              <th>Setting</th><th>Effect</th><th>Details</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @rows} id={row.key} class="scroll-mt-20">
              <td class="min-w-48">
                <code class="font-mono text-xs break-all">{row.key}</code>
                <p class="font-medium">{row.label}</p>
                <p class="text-xs text-muted">{row.group_label}</p>
                <span
                  :if={@managed and row.presentation == :shown}
                  id={"reference-managed-#{row.key}"}
                  class="ix-tag mt-1 inline-block"
                >
                  managed by your host
                </span>
              </td>
              <td class="min-w-64 max-w-prose">
                <p>{row.description}</p>
                <p :if={row.note} class="mt-1 text-xs text-muted">{row.note}</p>
                <.link
                  :if={row.section}
                  navigate={Docs.url(row.section)}
                  class="link link-primary mt-1 inline-block text-xs"
                >
                  {Text.section_title(row.section)}
                </.link>
              </td>
              <td class="min-w-56">
                <dl class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-0.5 text-xs">
                  <dt class="text-muted">Control</dt>
                  <dd>{Text.control(row)}</dd>
                  <dt class="text-muted">Default</dt>
                  <dd class="font-mono break-all">{Text.default(row.default)}</dd>
                  <dt class="text-muted">Environment</dt>
                  <dd class="font-mono break-all">{row.env || "—"}</dd>
                  <dt class="text-muted">Scope</dt>
                  <dd>{row.scope}</dd>
                  <dt class="text-muted">Applies</dt>
                  <dd>{Text.applies(row.apply)}</dd>
                  <dt :if={@managed} class="text-muted">Owner</dt>
                  <dd :if={@managed}>{Text.owner(row.owner)}</dd>
                </dl>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.panel>
    """
  end

  defp sections_label(page) do
    case Enum.count(page.sections, &(&1.level == 2)) do
      1 -> "1 section"
      n -> "#{n} sections"
    end
  end
end
