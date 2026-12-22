defmodule IxwayWeb.Configure.RoutingPolicyChange do
  @moduledoc """
  A routing default staged on Gateway › Routing › Routing Policy
  (`IxwayWeb.Configure.ReviewObject`, ADR-0249 decision 6): the default
  routing profile of the organization, a team, a person or a project, and
  for all but a project whether it is locked.

  The payload names the level, its row and the default as staged; the
  revision is the default and lock the editor read. The review text and the
  write are `Ixway.Operator.RoutingChanges`', the checked writer a
  control-MCP plan's `routing.policy.default` applies through too:
  `commit/2` re-checks the viewer's `configure_gateway` (assurance
  included), refuses a row someone changed since, refuses a profile the
  level's keys could not use, and writes through the org model's own checked
  functions, which authorize `project_configure` for the row's project and
  log the change. So the refusal a forged event earns is the one the admin
  API and a plan give.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Operator.RoutingChanges

  # The same levels as `RoutingChanges.policy_levels/0`, kept literal so the
  # page has no compile-time dependency on the writer.
  @kinds ~w(organization team person project)

  @doc "The levels a default can be staged on."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The draft key for one level's default."
  @spec key(kind :: String.t(), id :: String.t()) :: String.t()
  def key(kind, id) when kind in @kinds, do: "routing:policy:#{kind}:#{id}"

  @doc """
  The change for `kind`/`id` staging `default` (a profile name or nil) and
  `locked`, against the row as it is now. `{:error, :not_found}` for no such
  row.
  """
  @spec build(
          kind :: String.t(),
          id :: String.t(),
          default :: String.t() | nil,
          locked :: boolean()
        ) ::
          {:ok, map()} | {:error, :not_found}
  def build(kind, id, default, locked) when kind in @kinds do
    with {:ok, row} <- RoutingChanges.policy_row(kind, id) do
      before = RoutingChanges.policy_state(kind, row)

      {:ok,
       %{
         key: key(kind, row.id),
         object: __MODULE__,
         payload: %{
           kind: kind,
           id: row.id,
           name: RoutingChanges.policy_name(kind, row),
           default: default,
           locked: RoutingChanges.effective_lock(kind, default, locked),
           before: before
         },
         revision: before
       }}
    end
  end

  def build(_kind, _id, _default, _locked), do: {:error, :not_found}

  @doc "Whether the change stages nothing: the default and lock as they are."
  @spec unchanged?(change :: map()) :: boolean()
  def unchanged?(%{payload: %{default: default, locked: locked, before: before}}),
    do: before == %{default: default, locked: locked}

  @impl true
  def review_entry(%{payload: payload}) do
    review = RoutingChanges.policy_review(Map.put(payload, :level, payload.kind))

    %{
      label: review.label,
      scope: level_label(payload.kind),
      before: review.before,
      after: review.after,
      consequences: review.consequences
    }
  end

  @impl true
  def commit(scope, %{payload: payload, revision: revision}) do
    RoutingChanges.set_policy_default(
      scope,
      payload.kind,
      payload.id,
      payload.default,
      revision,
      locked: payload.locked
    )
  end

  @doc "A level's name as the page writes it."
  @spec level_label(kind :: String.t()) :: String.t()
  defdelegate level_label(kind), to: RoutingChanges
end
