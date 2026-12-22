defmodule Ixway.Management.Runtime do
  @moduledoc "Scoped per-boot lifecycle intent; provider/task termination remains external."
  alias Ixway.{Management, Repo, RuntimeLifecycle, RuntimeMetrics}
  alias Ixway.Management.Assertion
  alias Ixway.SharedRuntime.TenantMetrics

  @doc "Returns the installation’s current runtime lifecycle state to an authorized caller."
  @spec status(token :: String.t()) :: {:ok, map()} | {:error, atom()}
  def status(token) do
    with {:ok, identity} <- Management.identity(),
         {:ok, _} <- Assertion.verify(token, identity, "runtime:read"),
         do: {:ok, RuntimeLifecycle.status() |> Map.put("installation_id", identity.id)}
  end

  @doc "Reports the runtime’s current durability checks and installation identity."
  @spec durability(token :: String.t()) :: {:ok, map()} | {:error, atom()}
  def durability(token) do
    with {:ok, identity} <- Management.identity(),
         {:ok, _} <- Assertion.verify(token, identity, "runtime:read"),
         do:
           {:ok, RuntimeLifecycle.durability_status() |> Map.put("installation_id", identity.id)}
  end

  @doc "Returns authorized runtime metrics for this installation."
  @spec metrics(token :: String.t()) :: {:ok, map()} | {:error, atom()}
  def metrics(token) do
    with {:ok, identity} <- Management.identity(),
         {:ok, _} <- Assertion.verify(token, identity, "runtime:read"),
         {:ok, metrics} <- RuntimeMetrics.status(),
         do: {:ok, Map.put(metrics, "installation_id", identity.id)}
  end

  @doc "Reports metrics for the verified ingress scope and rejects caller-supplied scope selectors."
  @spec scoped_metrics(token :: String.t(), params :: map()) :: {:ok, map()} | {:error, atom()}
  def scoped_metrics(token, params) do
    with {:ok, identity} <- Management.identity(),
         {:ok, _} <- Assertion.verify(token, identity, "runtime:read"),
         :ok <- no_scope_selector(params),
         {:ok, metrics} <- RuntimeMetrics.scoped_status(),
         do: {:ok, Map.put(metrics, "installation_id", identity.id)}
  end

  @doc "Read diagnostics inside the composed ingress's verified tenant scope."
  @spec tenant_metrics(params :: map()) :: {:ok, map()} | {:error, atom()}
  def tenant_metrics(params) do
    with :ok <- no_scope_selector(params), do: TenantMetrics.latest()
  end

  defp no_scope_selector(params) when map_size(params) == 0, do: :ok
  defp no_scope_selector(_params), do: {:error, :invalid_input}

  @doc "Records an authorized drain request for the selected runtime boot outside any enclosing transaction."
  @spec drain(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def drain(token, payload) do
    if Repo.in_transaction?() do
      {:error, :outer_transaction}
    else
      commit_and_begin(token, payload)
    end
  end

  defp commit_and_begin(token, payload) do
    with {:ok, intent} <-
           Management.command(token, "runtime:write", "runtime.drain", payload, fn identity, _ ->
             prepare_intent(identity, payload)
           end),
         {:ok, _} <- RuntimeLifecycle.begin(payload) do
      {:ok, intent}
    end
  end

  defp prepare_intent(identity, payload) do
    with :ok <- RuntimeLifecycle.validate(payload),
         :ok <- claim_boot(identity, payload),
         do:
           {:ok, Map.merge(payload, %{"status" => "committed", "installation_id" => identity.id})}
  end

  # command/5 already holds Installation.lock!/0. Only one immutable drain intent
  # can commit for this incarnation, even if another caller reaches SQL before
  # the first request starts its node-local effect after commit.
  defp claim_boot(identity, payload) do
    case Repo.query!(
           "SELECT 1 FROM management_receipts WHERE installation_id=$1::text::uuid AND kind='runtime.drain' AND result->>'node_instance'=$2 LIMIT 1",
           [identity.id, payload["node_instance"]]
         ).rows do
      [] -> :ok
      _ -> {:error, :idempotency_conflict}
    end
  end
end
