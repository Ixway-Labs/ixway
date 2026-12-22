defmodule Ixway.Operator.SubscriptionPools do
  @moduledoc """
  Structured pool edits over routing profiles and connection ownership. Pools
  reuse the routing profile's revision fence, authority, review and deletion
  checks. Ownership edits fence the entire connection under the topology lock;
  they never change or duplicate a subscription credential.
  """
  import Ecto.Query
  alias Ixway.{Access, Changes, Repo}
  alias Ixway.Accounts.User
  alias Ixway.Gateway.{Backend, Intent, SubscriptionPool}
  alias Ixway.Operator.{Connections, GatewayChanges, GatewayConfig, GatewayEditor, RoutingChanges}
  alias Ixway.Org.Unit

  @doc "Lists users and teams for pool ownership when the caller may configure the gateway."
  @spec options(scope :: term()) :: map()
  def options(scope) do
    if Access.permitted_for?(Access.current(scope), :configure_gateway, nil),
      do: directory_options(),
      else: %{users: [], teams: []}
  end

  defp directory_options do
    %{
      users:
        Repo.all(
          from u in User, where: u.status == "active", order_by: u.email, select: {u.email, u.id}
        ),
      teams:
        Repo.all(
          from u in Unit,
            where: u.status == "active" and u.kind == "team",
            order_by: u.path,
            select: {u.path, u.id}
        )
    }
  end

  @doc "Builds a routing profile from the selected targets and their subscription pool settings."
  @spec profile(document :: map(), params :: map(), saved :: map() | nil) ::
          {:ok, map()} | {:error, term()}
  def profile(document, params, saved) do
    {selected, targets} = selected_targets(document, params)

    targets =
      if params["model_selection"] == "all", do: targets, else: preserve_approvals(targets, saved)

    pool = pool_metadata(params)
    profile = build_profile(params, saved, targets, pool)

    with _ <- SubscriptionPool.metadata!(pool),
         true <- valid_members?(selected, targets, params),
         :ok <- scope_exists(pool),
         :ok <-
           RoutingChanges.check_profile(
             document,
             saved_name(saved),
             profile,
             GatewayEditor.profile_revision(saved)
           ) do
      {:ok, profile}
    else
      false -> {:error, "Choose subscriptions and models available to every member."}
      error -> error
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp saved_name(nil), do: nil
  defp saved_name(profile), do: profile["name"]

  defp selected_targets(document, params) do
    selected =
      document["backends"]
      |> Enum.map(&GatewayConfig.runtime_backend!/1)
      |> Enum.map(&Backend.from_config!/1)
      |> Enum.filter(&(&1.id in Map.get(params, "members", [])))

    targets =
      for backend <- selected,
          model <-
            if(params["model_selection"] == "all",
              do: Backend.served_models(backend),
              else: Map.get(params, "models", [])
            ),
          Backend.serves?(backend, model),
          do: %{"backend" => backend.id, "model" => model}

    {selected, targets}
  end

  defp preserve_approvals(targets, nil), do: targets

  defp preserve_approvals(targets, saved) do
    previous = saved["targets"]
    backends = MapSet.new(previous, & &1["backend"])
    models = MapSet.new(previous, & &1["model"])

    Enum.filter(targets, fn target ->
      target in previous or not MapSet.member?(backends, target["backend"]) or
        not MapSet.member?(models, target["model"])
    end)
  end

  defp valid_members?(selected, targets, params) do
    ids = MapSet.new(targets, & &1["backend"])
    common = SubscriptionPool.common_models(selected)

    selected != [] and length(selected) == length(Enum.uniq(Map.get(params, "members", []))) and
      Enum.all?(selected, &MapSet.member?(ids, &1.id)) and
      (params["model_selection"] == "all" or
         Enum.all?(Map.get(params, "models", []), &(&1 in common)))
  end

  @doc "Checks a reviewed pool's common models for both Configure and control-MCP writes."
  @spec check_models(document :: map(), profile :: map()) :: :ok | {:error, String.t()}
  def check_models(_document, %{"subscription_pool" => %{"model_selection" => "all"}}), do: :ok

  def check_models(document, %{"subscription_pool" => %{}} = profile) do
    config = GatewayConfig.to_runtime!(%{document | "intents" => [profile]})
    intent = config |> Keyword.fetch!(:intents) |> hd() |> Intent.from_config!()
    backends = Enum.map(config[:backends], &Backend.from_config!/1)

    if intent.targets != [] and
         SubscriptionPool.shared_targets(intent, backends) == intent.targets,
       do: :ok,
       else: {:error, "Pool models must be available and approved on every member subscription."}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  def check_models(_document, _profile), do: :ok

  defp pool_metadata(params),
    do: %{
      "type" => params["type"],
      "scope" => params["scope"],
      "model_selection" => Map.get(params, "model_selection", "selected"),
      "scope_id" => if(params["scope"] != "organization", do: params["scope_id"])
    }

  defp build_profile(params, saved, targets, pool) do
    Map.merge(saved || RoutingChanges.blank_profile(), %{
      "name" => String.trim(Map.get(params, "name", "")),
      "display_name" => String.trim(Map.get(params, "label", "")),
      "subscription_pool" => pool,
      "capability" => Map.get(params, "capability", "standard"),
      "targets" => targets,
      "fallbacks" => %{},
      "strategy" => %{
        "module" => "Ixway.Gateway.Routing.Pool",
        "opts" => %{
          "objective" => Map.get(params, "objective", "round_robin"),
          "window" => Map.get(params, "window", "limiting")
        }
      },
      "mode" => Map.get(params, "mode", "enforce"),
      "pin" => params["pin"] == "true"
    })
  end

  @doc "Verifies that the proposed pool owner or scope still exists."
  @spec scope_exists(pool :: map()) :: :ok | {:error, String.t()}
  def scope_exists(%{"scope" => "organization", "scope_id" => nil}), do: :ok

  def scope_exists(%{"scope" => "user", "scope_id" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> exists(from u in User, where: u.id == ^id and u.status == "active")
      _ -> {:error, "Choose an active person for this pool."}
    end
  end

  def scope_exists(%{"scope" => "team", "scope_id" => id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        exists(from u in Unit, where: u.id == ^id and u.status == "active" and u.kind == "team")

      _ ->
        {:error, "Choose an active team for this pool."}
    end
  end

  def scope_exists(_pool), do: {:error, "Choose an active person or team for this pool."}

  defp exists(query),
    do:
      if(Repo.exists?(query),
        do: :ok,
        else: {:error, "The pool's owner no longer exists or is inactive."}
      )

  @doc "Checks current authority before changing ownership at the expected connection revision."
  @spec put_owner(
          scope :: term(),
          id :: String.t(),
          policy :: map() | nil,
          expected :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def put_owner(scope, id, policy, expected) do
    Access.with_authority(scope, GatewayChanges.authority(scope), nil, fn ->
      Connections.put_subscription_owner(id, policy, expected, Changes.actor_id(scope))
    end)
  end

  @doc "Fences connection identity and ownership together, preserving unrelated edits."
  @spec owner_revision(document :: map(), id :: String.t()) :: String.t()
  def owner_revision(document, id) do
    backend = Enum.find(document["backends"] || [], &(&1["id"] == id))

    GatewayEditor.profile_revision(%{
      "backend" => backend,
      "owner" => get_in(document, ["subscription_owners", id])
    })
  end

  @doc false
  @spec edit_owner(document :: map(), change :: {String.t(), map() | nil, String.t()}) ::
          {:ok, map()} | {:error, :stale_revision | String.t()}
  def edit_owner(document, {id, policy, expected}) do
    backend = Enum.find(document["backends"] || [], &(&1["id"] == id))

    with true <- backend != nil and owner_revision(document, id) == expected,
         policy <- SubscriptionPool.owner_policy!(policy),
         :ok <-
           if(policy,
             do: scope_exists(%{"scope" => "user", "scope_id" => policy["user_id"]}),
             else: :ok
           ) do
      owners = Map.get(document, "subscription_owners", %{})
      owners = if policy, do: Map.put(owners, id, policy), else: Map.delete(owners, id)
      GatewayConfig.validate(Map.put(document, "subscription_owners", owners))
    else
      false -> {:error, :stale_revision}
      error -> error
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end
end
