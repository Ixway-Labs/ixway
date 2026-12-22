defmodule IxwayWeb.Gateway.Destinations do
  @moduledoc "Gateway landing page with the operational views available to this reader."
  use IxwayWeb, :html

  alias IxwayWeb.AccessPolicy

  @descriptions %{
    routing: "Inspect routing decisions and pricing, or manage routing profiles and policy.",
    cfg_providers: "Manage providers, models and subscription connections.",
    cfg_optimization: "Manage request compression, prompt caching and response caching."
  }

  @doc "Renders the gateway destinations admitted by the reader's current navigation policy."
  @spec overview(assigns :: map()) :: Phoenix.LiveView.Rendered.t()
  def overview(assigns) do
    admission = AccessPolicy.nav_admission_cached(assigns.current_scope)

    gateway = Enum.find(Layouts.nav_spaces(), &(&1.id == :gateway))

    destinations =
      for heading <- gateway.headings,
          page <- heading.entries,
          description = @descriptions[page.id],
          AccessPolicy.nav_entry?(admission, page.id),
          do: {page, description}

    assigns = assign(assigns, :destinations, destinations)

    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:gateway_overview}
    >
      <.page_heading title="Gateway overview" />
      <div id="gateway-destinations" class="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
        <.link
          :for={{page, description} <- @destinations}
          navigate={page.path}
          class="group flex items-start gap-3 rounded-box border border-base-300 bg-base-100 p-4 hover:border-primary focus-visible:outline-primary"
        >
          <.icon name={page.icon} class="mt-0.5 size-5 shrink-0 text-primary-text" />
          <span>
            <span class="block font-semibold group-hover:underline">{page.label}</span>
            <span class="mt-1 block text-sm text-muted">{description}</span>
          </span>
        </.link>
      </div>
    </Layouts.app>
    """
  end
end
