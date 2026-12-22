defmodule IxwayWeb.Configure.RoutingProfileChange do
  @moduledoc """
  A routing profile edit staged in Gateway › Routing › Profiles' draft
  (`IxwayWeb.Configure.ReviewObject`, ADR-0248 decision 2).

  The payload is the whole profile as the topology document spells it, and
  the name it was opened under (`nil` for a new one). The revision is
  `Ixway.Operator.GatewayEditor.profile_revision/1` of the profile as the
  editor read it, so the save refuses a profile someone else changed since,
  while an edit elsewhere in the document does not conflict with it.
  Deletion carries `%{delete: name}` at the reviewed revision instead and
  commits through `RoutingChanges.delete_profile/3`.

  The review text and the write are `Ixway.Operator.RoutingChanges`', the
  checked writer a control-MCP plan's `routing.profile.put` applies through
  too: `commit/2` re-checks the viewer's authority for the topology document
  (assurance included) and writes under the topology lock, so the refusal a
  forged event earns is the same one a stale tab or a stale plan earns.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Intelligence.{Assignments, Connections}
  alias Ixway.Operator.{GatewayConfig, RoutingChanges}
  alias IxwayWeb.Configure.RoleKeyChange

  @doc "The draft key for a profile opened under `name`, or a new one."
  @spec key(name :: String.t() | :new) :: String.t()
  def key(:new), do: "routing:profile:new"
  def key(name) when is_binary(name), do: "routing:profile:" <> name

  @impl true
  def review_entry(%{payload: %{delete: name}}) do
    %{
      label: "Delete routing profile " <> name,
      scope: "Instance",
      before: name,
      after: "Deleted",
      consequences: [
        "Requests naming this profile will no longer route through it. Update clients before deleting it.",
        "Routing defaults must be reassigned and experiments stopped first. Key and project allowlists stay unchanged.",
        "Recorded decisions and usage history are kept."
      ]
    }
  end

  def review_entry(%{payload: %{profile: profile, original: original}}) do
    review = RoutingChanges.profile_review(original && saved(original), profile)

    %{
      label: review.label,
      scope: "Instance",
      before: review.before,
      after: review.after,
      consequences: review.consequences ++ private_effects(profile)
    }
  end

  @impl true
  def commit(scope, %{payload: %{delete: name}, revision: revision}),
    do: RoutingChanges.delete_profile(scope, name, revision)

  def commit(scope, %{payload: %{profile: profile, original: original}, revision: revision}) do
    with :ok <- private_assignment(scope, profile),
         do: RoutingChanges.put_profile(scope, original, profile, revision)
  end

  defp private_effects(profile) do
    name = profile |> Assignments.judge_model() |> Assignments.connection_name()

    if name do
      [
        "Use Intelligence connection #{name} for this judge. When calls are enabled, Ixway uses a dedicated routing role key and creates it if needed."
      ]
    else
      []
    end
  end

  defp private_assignment(scope, profile) do
    model = Assignments.judge_model(profile)

    case Assignments.connection_name(model) do
      nil ->
        :ok

      name ->
        with :ok <- Ixway.ManagedPolicy.setting_write(Connections.setting()),
             :ok <- Ixway.Access.authorize(scope, :configure_intelligence),
             true <- Connections.selector(name) == model do
          routing_key(scope, profile)
        else
          false ->
            {:error, "The Intelligence connection changed. Choose its current destination again."}

          error ->
            error
        end
    end
  end

  defp routing_key(_scope, %{"strategy" => %{"opts" => %{"call" => "off"}}}), do: :ok

  defp routing_key(scope, profile) do
    call = get_in(profile, ["strategy", "opts", "call"])

    if call in ["blocking", "deferred"] or
         strategy_module(profile) == Ixway.Gateway.Routing.Classifier do
      with {:ok, _} <- RoleKeyChange.commit(scope, RoleKeyChange.change("routing")), do: :ok
    else
      :ok
    end
  end

  @doc "The saved profile named `name`, as the document spells it, or nil."
  @spec saved(name :: String.t()) :: map() | nil
  def saved(name), do: RoutingChanges.saved_profile(GatewayConfig.editable(), name)

  @doc """
  Each field the draft changes, as `{label, before, after}` in the editor's
  own words.
  """
  @spec changes(saved :: map() | nil, draft :: map()) :: [{String.t(), String.t(), String.t()}]
  defdelegate changes(saved, draft), to: RoutingChanges, as: :profile_changes

  @doc "The shipped strategy module a document profile names, or nil."
  @spec strategy_module(profile :: map()) :: module() | nil
  defdelegate strategy_module(profile), to: RoutingChanges
end
