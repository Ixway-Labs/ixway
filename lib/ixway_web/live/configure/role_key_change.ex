defmodule IxwayWeb.Configure.RoleKeyChange do
  @moduledoc """
  Creating one of ixway's own role keys, staged in Settings › Intelligence's
  draft (`IxwayWeb.Configure.ReviewObject`): the key labeling through ixway
  (`extraction`), the ladder's escalation (`classification`) or Ask (`ask`)
  calls this gateway with. The readiness checklist and the labeling setup
  stage it; Save creates it with the rest of the page's draft. Connections use
  the same review for the rate-limited compatibility-check key.

  The token is never shown: the loopback authenticates internally, as Ask's
  own "Create the Ask key" does. Capture is off, as
  `mix ixway.gen.key --role` defaults it, since each call already settles as
  its own ledger row.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  import Ecto.Query

  alias Ixway.{Access, Admin, ManagedPolicy, Repo}
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Intelligence.Verification
  alias IxwayWeb.Configure.IntelligenceReadiness

  @prefix "intelligence:role-key:"

  @doc "The draft change that creates `role`'s key."
  @spec change(role :: String.t()) :: map()
  def change(role),
    do: %{key: @prefix <> role, object: __MODULE__, payload: %{"role" => role}, revision: nil}

  @impl true
  def review_entry(%{payload: %{"role" => "intelligence_check"}}) do
    %{
      label: "Prepare compatibility checks",
      scope: "Instance",
      before: "No check key",
      after: "Dedicated check key",
      consequences: [
        "Create an internal key for up to six synthetic calls per minute with raw capture off.",
        "Save prepares the key. A model receives a request only when you choose a compatibility check."
      ]
    }
  end

  def review_entry(%{payload: %{"role" => role}}) do
    %{
      label: "#{noun(role)} (role: #{role})",
      scope: "Instance",
      before: "none active",
      after: "created",
      consequences: [
        "#{feature(role)} calls this gateway with it, so each call is routed, priced and " <>
          "settled against it. Its token is never shown."
      ]
    }
  end

  def review_entry(_change),
    do: %{label: "Key", scope: "Instance", before: "none active", after: "created"}

  @impl true
  def commit(scope, %{payload: %{"role" => "intelligence_check"}}),
    do: Verification.prepare_key(scope)

  def commit(scope, %{payload: %{"role" => role}}) do
    cond do
      role not in ["routing" | IntelligenceReadiness.key_roles()] ->
        {:error, "Not saved: only ixway's own role keys are created here."}

      ManagedPolicy.managed?() or not Access.allowed?(scope, :configure_intelligence) ->
        {:error, :forbidden}

      role == "routing" and not Access.allowed?(scope, :configure_gateway) ->
        {:error, :forbidden}

      durable_key?(role) ->
        {:ok, :exists}

      true ->
        suffix = 3 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

        with {:ok, key, _token} <-
               Admin.create_key(scope, %{
                 name: "#{role}-#{suffix}",
                 role: role,
                 raw_capture: false
               }),
             do: {:ok, key}
    end
  end

  def commit(_scope, _change), do: {:error, "Not saved: the key change is malformed."}

  # The enclosing review holds the authority lock. Read the authoritative rows
  # since the after-commit update to the role cache can still be in flight.
  defp durable_key?(role) do
    ids =
      Repo.all(
        from k in Key,
          where: k.role == ^role and k.status in ["active", "qualified"],
          select: k.id
      )

    {rows, _started} = Keys.load_projection(ids, lock: false)
    Enum.any?(rows, fn {_key, allowed} -> allowed end)
  end

  defp noun("extraction"), do: "Labeling key"
  defp noun("classification"), do: "Escalation key"
  defp noun("ask"), do: "Ask key"
  defp noun(_role), do: "Key"

  defp feature("extraction"), do: "Labeling through ixway"
  defp feature("classification"), do: "Escalation through ixway"
  defp feature("ask"), do: "Ask"
  defp feature(_role), do: "ixway"
end
