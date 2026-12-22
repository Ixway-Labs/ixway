defmodule IxwayWeb.Configure.Area do
  @moduledoc """
  One Configure area's page, as `IxwayWeb.SettingsLive` renders it.

  Every area but Access is served by the one LiveView, so a patch between
  areas, a search hit in another area and an upload in progress all stay in
  one process. The LiveView owns the frame (heading, tabs, search, flashes)
  and the data every page shares; an area module owns what is inside the
  frame: its tabs' editors, panels and rows, the commands they send, and
  the data only it reads.

  `IxwayWeb.Configure` stays the authority on which areas and tabs exist,
  where they live and who may open them.
  """

  @doc """
  The page's content for `assigns.tab` (`nil` for an area without tabs).
  The caller passes the inputs the area renders so unrelated updates can skip it.
  """
  @callback tab(assigns :: map()) :: Phoenix.LiveView.Rendered.t()

  @doc "The commands this area answers (`[]` for none). Event names are unique across areas."
  @callback events() :: [String.t()]

  @doc "Answers one of `events/0`, after the LiveView has authorized it."
  @callback handle_event(
              event :: String.t(),
              params :: map(),
              socket :: Phoenix.LiveView.Socket.t()
            ) ::
              {:noreply, Phoenix.LiveView.Socket.t()}

  @doc """
  Why saving the open page's draft would be refused, when the area can tell
  before the save (a staged routing profile that does not validate), or
  `nil`. The review bar shows it beside Save.
  """
  @callback review_problem(assigns :: map()) :: String.t() | nil

  @optional_callbacks handle_event: 3, review_problem: 1
end
