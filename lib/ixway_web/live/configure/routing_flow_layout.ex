defmodule IxwayWeb.Configure.RoutingFlowLayout do
  @moduledoc """
  Where a person moved the nodes of a routing profile's flow (ADR-0288): a
  viewing preference, never part of the profile. Nothing here is staged,
  saved to the gateway's configuration or written to the database.

  The flow's canvas lets a person drag its nodes and nothing else
  (`Hakushi.Components.canvas/1` with `readonly={:arrange}`), whether or
  not they may edit the profile. Each move reaches the Configure LiveView
  (`moved/2`), which keeps the places per profile in its assigns
  (`:routing_flow_layouts`, `%{profile => %{node_id => {x, y}}}`) and hands
  them to `IxwayWeb.Configure.RoutingFlow.graph/3` as `positions:`. The
  canvas diffs every graph it is given against the one it holds, so a graph
  re-drawn after an edit without these places would move each node back;
  with them, it is the graph the canvas already shows.

  The same places are kept in the browser too: each change is pushed to
  the page (`"routing-flow-layout"`, `assets/js/flow_layout.js`), which
  writes them to `localStorage`, and the page sends what it kept as a
  connect param (`"routing_flow_layout"`) when the LiveView mounts
  (`init/1`). What comes back from the browser is checked like any input:
  bounded counts, node ids of the flow's own shape, finite coordinates.
  Reset layout (`reset/1`) forgets a profile's places.

  A profile not saved yet keeps its places under `"new"`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, get_connect_params: 1, push_event: 3]

  @param "routing_flow_layout"
  @event "routing-flow-layout"
  @max_profiles 32
  @max_nodes 64
  @max_name 128
  @max_coordinate 100_000
  @node_id ~r/\A[a-z][a-z0-9-]{0,63}\z/

  @typedoc "A profile's places: each moved node's id and its top left corner."
  @type places :: %{String.t() => {number(), number()}}

  @doc "Takes the places the browser kept, from the connect params, at mount."
  @spec init(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    stored = if connected?(socket), do: get_connect_params(socket), else: nil
    assign(socket, :routing_flow_layouts, from_params(stored))
  end

  @doc """
  The layouts in connect params (`%{"routing_flow_layout" => %{profile =>
  %{node_id => [x, y]}}}`), checked: anything of another shape is dropped.
  """
  @spec from_params(params :: map() | nil) :: %{String.t() => places()}
  def from_params(%{@param => stored}) when is_map(stored) do
    for {profile, nodes} <- Enum.take(stored, @max_profiles),
        is_binary(profile) and byte_size(profile) in 1..@max_name,
        places = places(nodes),
        places != %{},
        into: %{},
        do: {profile, places}
  end

  def from_params(_params), do: %{}

  defp places(nodes) when is_map(nodes) do
    for {id, [x, y]} <- Enum.take(nodes, @max_nodes),
        is_binary(id) and Regex.match?(@node_id, id),
        coordinate?(x) and coordinate?(y),
        into: %{},
        do: {id, {x, y}}
  end

  defp places(_nodes), do: %{}

  defp coordinate?(value), do: is_number(value) and abs(value) <= @max_coordinate

  @doc "The key a profile's places are kept under: its name, or `\"new\"`."
  @spec key(open :: String.t() | :new) :: String.t()
  def key(:new), do: "new"
  def key(name) when is_binary(name), do: name

  @doc "The places kept for the open profile (`open`, as the editor has it)."
  @spec for_profile(layouts :: map() | nil, open :: String.t() | :new | nil) :: places()
  def for_profile(_layouts, nil), do: %{}
  def for_profile(layouts, open), do: Map.get(layouts || %{}, key(open), %{})

  @doc """
  Keeps where the person moved nodes of the open profile's flow
  (`[{id, x, y}]`, from Hakushi's move), and tells the browser.
  """
  @spec moved(
          socket :: Phoenix.LiveView.Socket.t(),
          moves :: [{String.t(), number(), number()}]
        ) ::
          Phoenix.LiveView.Socket.t()
  def moved(socket, moves) do
    with_open(socket, fn places ->
      moves =
        for {id, x, y} <- moves,
            Regex.match?(@node_id, id),
            coordinate?(x) and coordinate?(y),
            do: {id, {x, y}}

      places |> Map.merge(Map.new(moves)) |> Enum.take(@max_nodes) |> Map.new()
    end)
  end

  @doc "Forgets where the open profile's nodes were moved: the computed layout again."
  @spec reset(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset(socket), do: with_open(socket, fn _places -> %{} end)

  @doc """
  After the task at `index` was removed, the branches below it are one
  place higher in the task list, and so in their node ids (`lane-<index>`):
  each keeps the place it was moved to, and the removed one's is forgotten.
  """
  @spec removed(socket :: Phoenix.LiveView.Socket.t(), index :: non_neg_integer()) ::
          Phoenix.LiveView.Socket.t()
  def removed(socket, index) do
    with_open(socket, fn places ->
      for {id, place} <- places, id = shift(id, index), id, into: %{}, do: {id, place}
    end)
  end

  @doc "Forgets where the open profile's branches were moved, when its tasks went at once."
  @spec lanes_cleared(socket :: Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def lanes_cleared(socket) do
    with_open(socket, fn places ->
      for {id, place} <- places, not String.starts_with?(id, "lane-"), into: %{}, do: {id, place}
    end)
  end

  @doc """
  A new profile was saved under `name`: its places move from `"new"` to that
  name, so the saved profile opens as it was arranged and the next new one
  opens at its own layout.
  """
  @spec renamed(socket :: Phoenix.LiveView.Socket.t(), from :: :new, name :: String.t()) ::
          Phoenix.LiveView.Socket.t()
  def renamed(socket, from, name) when is_binary(name) do
    layouts = socket.assigns[:routing_flow_layouts] || %{}

    case Map.pop(layouts, key(from)) do
      {nil, _layouts} ->
        socket

      {places, layouts} ->
        socket
        |> assign(:routing_flow_layouts, Map.put(layouts, name, places))
        |> push_event(@event, %{profile: key(from), nodes: %{}})
        |> push_event(@event, %{profile: name, nodes: wire(places)})
    end
  end

  defp shift("lane-" <> rest = id, index) do
    case Integer.parse(rest) do
      {^index, ""} -> nil
      {at, ""} when at > index -> "lane-#{at - 1}"
      _other -> id
    end
  end

  defp shift(id, _index), do: id

  defp with_open(%{assigns: %{profile_editor: %{open: open}}} = socket, change)
       when open == :new or is_binary(open) do
    key = key(open)
    layouts = socket.assigns[:routing_flow_layouts] || %{}
    before = Map.get(layouts, key, %{})
    places = change.(before)

    if places == before do
      socket
    else
      layouts =
        if places == %{}, do: Map.delete(layouts, key), else: Map.put(layouts, key, places)

      socket
      |> assign(:routing_flow_layouts, layouts)
      |> push_event(@event, %{profile: key, nodes: wire(places)})
    end
  end

  defp with_open(socket, _change), do: socket

  defp wire(places), do: Map.new(places, fn {id, {x, y}} -> {id, [x, y]} end)
end
