defmodule IxwayWeb.Configure.CategoriesChange do
  @moduledoc """
  Where categories come from (`extract.decisions`), staged in the page's
  review draft by `IxwayWeb.ExtractionDecisionsComponent`
  (`IxwayWeb.Configure.ReviewObject`, ADR-0248 decision 2).

  The payload is the whole policy as the editor built it, already validated
  by `Ixway.Observe.Extract.DecisionConfig`; the revision is the setting's,
  as the editor read it. `commit/2` re-checks the viewer's authority for the
  setting, that the connection is enabled and that listed keys are active
  client keys, then writes through `Ixway.Operator.Settings.put_checked/5`,
  which refuses a setting changed since it was staged.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Access
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.Extract.{DecisionConfig, Decisions}
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.Config

  @key "intelligence:categories"

  @doc "The draft key."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The stored policy in this editor's shape (a policy from before `scope` gains it)."
  @spec stored() :: map()
  def stored do
    policy = Settings.value!(Decisions.setting())

    case DecisionConfig.validate(policy) do
      {:ok, normalized} -> normalized
      {:error, _} -> DecisionConfig.defaults()
    end
  end

  @doc """
  Why `policy` cannot run yet, or `:ok`: its connection must be an enabled
  System One connection, and under `keys` every listed key an active client
  key.
  """
  @spec ready(policy :: map()) :: :ok | {:error, String.t()}
  def ready(%{"enabled" => false}), do: :ok

  def ready(policy) do
    cond do
      not match?({:ok, %{"enabled" => true}}, Config.fetch(policy["profile"])) ->
        {:error, "Choose an enabled System One connection."}

      policy["scope"] == "keys" and not Enum.all?(policy["key_ids"], &client_key?/1) ->
        {:error, "Choose active client keys only."}

      true ->
        :ok
    end
  end

  @doc "Active client keys a policy may list, as `{name, id}`."
  @spec client_keys() :: [{String.t(), String.t()}]
  def client_keys do
    Keys.list_keys()
    |> Enum.filter(&(&1.status == "active" and is_nil(&1.role)))
    |> Enum.map(&{&1.name, &1.id})
  end

  defp client_key?(id), do: Enum.any?(client_keys(), &(elem(&1, 1) == id))

  @impl true
  def review_entry(%{payload: %{"policy" => policy}}) do
    saved = stored()

    # Staged values are validated; a carried draft that no longer is shows
    # as no change, and `commit/2` refuses it.
    policy =
      case DecisionConfig.validate(policy) do
        {:ok, valid} -> valid
        {:error, _} -> saved
      end

    %{
      label: "Categories",
      scope: "Instance",
      before: describe(saved),
      after: describe(policy) <> if(new_round?(saved, policy), do: " · new round", else: ""),
      consequences: consequences(saved, policy)
    }
  end

  @impl true
  def commit(scope, %{payload: %{"policy" => policy}, revision: revision}) do
    setting = Decisions.setting()
    action = Settings.effective_authority(scope, Settings.authority(setting))

    Access.with_authority(scope, action, nil, fn ->
      with {:ok, policy} <- DecisionConfig.validate(policy),
           :ok <- ready(policy) do
        Settings.put_checked(scope, setting, policy, revision, "configure_categories")
      end
    end)
  end

  defp describe(%{"enabled" => false}), do: "Labeling model"

  defp describe(policy),
    do: "System One · #{policy["profile"]} · #{coverage(policy)}"

  defp coverage(%{"scope" => "all"}), do: "all client keys"
  defp coverage(%{"key_ids" => [_]}), do: "1 key"
  defp coverage(%{"key_ids" => keys}), do: "#{length(keys)} keys"

  # A save in this shape over a policy stored before `scope` also starts a
  # round: its generation was the whole old document.
  defp new_round?(saved, policy),
    do:
      saved["enabled"] and policy["enabled"] and
        DecisionConfig.generation(Settings.value!(Decisions.setting())) !=
          DecisionConfig.generation(policy)

  defp consequences(saved, policy) do
    Enum.reject(
      [
        paid(saved, policy),
        widened(saved, policy),
        new_round?(saved, policy) &&
          "Labeling jobs from now on classify again instead of reusing earlier answers: each " <>
            "covered turn or session costs one paid System One call when it is next labeled. " <>
            "Nothing re-runs by itself; Extract insights run afterwards re-classifies history " <>
            "on covered keys.",
        stopped(saved, policy),
        "Applies to future labeling jobs; existing labels stay."
      ],
      &(&1 in [nil, false])
    )
  end

  defp paid(%{"enabled" => true, "profile" => profile}, %{"profile" => profile}), do: nil

  defp paid(_saved, %{"enabled" => true} = policy),
    do:
      "Each labeled turn and session on #{coverage(policy)} makes one paid call to " <>
        "#{policy["profile"]}, within its budget and rate limits. It receives turn digests " <>
        "and session summaries."

  defp paid(_saved, _policy), do: nil

  defp widened(%{"enabled" => true, "scope" => "keys"}, %{"enabled" => true, "scope" => "all"}),
    do: "Covers every client key, not only the listed ones, so more labeling jobs make the call."

  defp widened(_saved, _policy), do: nil

  defp stopped(%{"enabled" => true}, %{"enabled" => false}),
    do: "Stops System One classification; the labeling model's categories apply."

  defp stopped(_saved, _policy), do: nil
end
