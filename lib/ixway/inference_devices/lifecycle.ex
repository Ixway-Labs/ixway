defmodule Ixway.InferenceDevices.Lifecycle do
  @moduledoc """
  Executable transition contract for a gateway-owned device/deployment snapshot.

  Events are trusted, already-authorized facts, not device-supplied commands.
  `:inventory_received`, `:provisioning_ready` and `:serving_ready` require fresh,
  fenced reports. Review, exposure, qualification and rejoin require their
  independent human/evidence authority. The device never writes this snapshot.

  Exposure is a further restriction on the existing backend lifecycle, not a
  replacement. `ready` here means the device admission gates are satisfied;
  project/model eligibility, authentication and budget still apply. Drain does
  not prove completion. No transition releases physical custody, including
  revocation or an engine-reported idle state. Existing qualified work receipts
  remain the only completion authority; this contract does not mint them.
  """

  alias Ixway.InferenceDevices.Contract

  @doc "A new, hidden identity with no capacity, evidence or execution authority."
  @spec new() :: map()
  def new do
    %{
      "enrollment" => "unpaired",
      "connectivity" => "offline",
      "inventory" => "unknown",
      "provisioning" => "unknown",
      "serving" => "unknown",
      "evidence" => "none",
      "exposure" => "hidden",
      "qualification" => "unqualified",
      "backend_lifecycle" => "disabled",
      "custody" => "unknown"
    }
  end

  @doc "Apply one trusted event, refusing invalid combinations and implicit promotions."
  @spec transition(state :: map(), event :: atom()) :: {:ok, map()} | {:error, atom()}
  def transition(state, event) do
    with :ok <- Contract.validate(:state, state),
         {:ok, next} <- apply_event(state, event),
         :ok <- Contract.validate(:state, next) do
      {:ok, next}
    else
      _error -> {:error, :invalid_transition}
    end
  end

  defp apply_event(%{"enrollment" => "unpaired"} = state, :pair),
    do: change(state, %{"enrollment" => "paired"})

  defp apply_event(%{"enrollment" => "paired"} = state, :connect),
    do: change(state, %{"connectivity" => "online"})

  defp apply_event(
         %{"enrollment" => "paired", "connectivity" => "online"} = state,
         :inventory_received
       ),
       do: change(state, %{"inventory" => "fresh"})

  defp apply_event(
         %{"enrollment" => "paired", "connectivity" => "online", "inventory" => "fresh"} = state,
         :provisioning_ready
       ),
       do: change(state, %{"provisioning" => "ready"})

  defp apply_event(
         %{
           "enrollment" => "paired",
           "connectivity" => "online",
           "inventory" => "fresh",
           "provisioning" => "ready"
         } = state,
         :serving_ready
       ),
       do: change(state, %{"serving" => "healthy"})

  defp apply_event(
         %{"enrollment" => "paired", "serving" => "healthy"} = state,
         :evidence_submitted
       ),
       do: change(state, %{"evidence" => "submitted"})

  defp apply_event(
         %{"evidence" => "submitted", "enrollment" => "paired"} = state,
         :evidence_reviewed
       ),
       do: change(state, %{"evidence" => "reviewed"})

  defp apply_event(%{"evidence" => "reviewed", "enrollment" => "paired"} = state, :expose),
    do: change(state, %{"exposure" => "approved", "backend_lifecycle" => "ready"})

  defp apply_event(%{"backend_lifecycle" => "ready"} = state, :qualify),
    do: change(state, %{"qualification" => "qualified"})

  defp apply_event(%{"enrollment" => "paired"} = state, :inventory_expired),
    do: change(state, Map.merge(withdraw(state), %{"inventory" => "stale"}))

  defp apply_event(%{"enrollment" => "paired"} = state, :serving_failed),
    do: change(state, Map.merge(withdraw(state), %{"serving" => "unavailable"}))

  defp apply_event(%{"enrollment" => "paired"} = state, event)
       when event in [:evidence_expired, :disable], do: change(state, withdraw(state))

  defp apply_event(%{"enrollment" => "paired"} = state, :drain),
    do: change(state, Map.merge(withdraw(state), %{"backend_lifecycle" => "draining"}))

  defp apply_event(%{"enrollment" => "paired"} = state, :disconnect),
    do:
      change(
        state,
        Map.merge(withdraw(state), %{"connectivity" => "offline", "inventory" => "stale"})
      )

  defp apply_event(%{"enrollment" => "paired"} = state, :reboot),
    do:
      change(
        state,
        Map.merge(withdraw(state), %{
          "connectivity" => "offline",
          "inventory" => "stale",
          "provisioning" => "unknown"
        })
      )

  defp apply_event(%{"enrollment" => "paired"} = state, :revoke),
    do:
      change(
        state,
        Map.merge(withdraw(state), %{
          "enrollment" => "revoked",
          "connectivity" => "offline",
          "inventory" => "stale"
        })
      )

  defp apply_event(%{"enrollment" => "revoked"} = state, :rejoin),
    do: {:ok, Map.merge(new(), %{"enrollment" => "paired", "custody" => state["custody"]})}

  defp apply_event(_state, _event), do: {:error, :invalid_transition}

  defp withdraw(state) do
    %{
      "backend_lifecycle" => "disabled",
      "serving" => "unknown",
      "evidence" => if(state["evidence"] == "none", do: "none", else: "stale"),
      "exposure" => if(state["exposure"] == "hidden", do: "hidden", else: "suspended"),
      "qualification" =>
        if(state["qualification"] == "unqualified", do: "unqualified", else: "withdrawn")
    }
  end

  defp change(state, changes), do: {:ok, Map.merge(state, changes)}
end
