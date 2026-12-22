defmodule IxwayWeb.AskLive do
  @moduledoc """
  `/ask` — a question box over the query surface (ADR-0069).

  The page is a heading around `IxwayWeb.AskPanel`, the one implementation
  of Ask's question UI, which the every-page drawer (`IxwayWeb.AskDrawerLive`,
  ADR-0141) renders too. What the panel does — the loop, the streamed
  answer, citations, charts, the cost, the prerequisite checklist and the
  consent copy — is documented there. The page renders it with the `ask`
  id prefix and no page context: a question asked here is about the whole
  gateway, and the drawer's opener is not drawn on this page.
  """

  use IxwayWeb, :live_view

  alias IxwayWeb.AskPanel

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :page_title, "Ask")}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      shell={assigns[:dashboard_shell]}
      jumon={assigns[:jumon]}
      tayori={assigns[:tayori]}
      flash={@flash}
      current_scope={@current_scope}
      active={:ask}
    >
      <div class="flex flex-col gap-4">
        <.page_heading
          title="Ask"
          scope="this gateway's data · every claim cites a query or a doc section"
        >
          <:info label="About Ask">
            A question over this gateway's own data or how ixway is configured, answered through this gateway. Every claim cites a query you can re-run or a doc section you can open.
          </:info>
        </.page_heading>

        <.live_component
          module={AskPanel}
          id="ask-panel"
          prefix="ask"
          mode={:page}
          user={@current_scope.user}
        />
      </div>
    </Layouts.app>
    """
  end
end
