defmodule IxwayWeb.Configure.LocalQualificationChange do
  @moduledoc "Small checked references for local trials, resource custody and task grants."
  @behaviour IxwayWeb.Configure.ReviewObject
  alias Ixway.Commands
  alias Ixway.Gateway.Qualification.{Authority, Contract}
  alias Ixway.LocalInference.{Control, Evidence, Resource, Run, Runner, Runs}
  alias Ixway.Repo
  alias IxwayWeb.Plugs.Gateway
  alias IxwayWeb.ProviderManagerComponent

  @doc "Carries a local operation and its expected revision into the review step."
  @spec change(atom(), map(), term()) :: map()
  def change(operation, payload, revision),
    do: %{
      key:
        "local-qualification:" <>
          Atom.to_string(operation) <> ":" <> change_target(operation, payload),
      object: __MODULE__,
      payload: Map.put(payload, :operation, operation),
      revision: revision
    }

  defp change_target(:resource, %{fields: fields}), do: fields["resource_key"]
  defp change_target(operation, %{key: key}) when operation in [:close, :grant], do: key
  defp change_target(operation, %{id: id}) when operation in [:trial, :cancel], do: id

  @impl true
  def review_entry(%{payload: payload}) do
    %{
      label: label(payload.operation),
      scope: "Standalone owner",
      before: "No new permission",
      after: target(payload),
      consequences: consequences(payload.operation) ++ details(payload)
    }
  end

  defp label(:resource), do: "Reserve a serial physical resource"
  defp label(:trial), do: "Approve and start a bounded helper trial"
  defp label(:grant), do: "Issue a five-minute finite-workflow grant"
  defp label(:close), do: "Close resource admission; retain active and uncertain work"
  defp label(:cancel), do: "Cancel future trial sends; retain uncertain engine work"

  defp target(%{operation: :resource, fields: fields}), do: fields["resource_key"]
  defp target(%{operation: :trial, id: id}), do: "Trial " <> id

  defp target(%{operation: :grant, key: key, entrypoint: entrypoint}),
    do: entrypoint <> " · credential " <> key

  defp target(%{operation: :close, key: key}), do: "Closed: " <> key
  defp target(%{operation: :cancel, id: id}), do: "Cancelled: " <> id

  defp max_seconds(seconds) when is_number(seconds), do: "#{seconds} seconds"
  defp max_seconds(_seconds), do: "—"

  defp details(%{operation: :trial, origin: origin} = payload) do
    summary = Map.get(payload, :summary, %{})

    [
      "#{summary["split"] || "Unknown split"} · #{summary["backend"]}/#{summary["model"]} · #{max_seconds(summary["max_seconds"])} · gateway #{origin}",
      "Resource #{summary["resource_key"]} generation #{summary["resource_generation"]}; immutable assertion: #{summary["assurance_ref"]}"
    ]
  end

  defp details(%{operation: :resource, fields: fields}),
    do: [
      "Gateway fence: #{fields["gateway_fence_ref"]}; engine fence: #{fields["engine_fence_ref"]}; ownership: #{fields["proof_ref"]}"
    ]

  defp details(%{operation: :grant, ids: ids}),
    do: ["Independent run pair: " <> Enum.join(ids, ", ")]

  defp details(_), do: []

  defp consequences(:trial),
    do: [
      "Runs two local tasks, at most four sends, 256 output tokens each, 120 seconds per task, within five minutes. Prompts and artifacts are retained. No cloud rescue or paid judge.",
      "Unknown usage or work completion stops the run. Fixture or protocol success alone does not establish model quality."
    ]

  defp consequences(:resource),
    do: [
      "The supplied fence references assert control of every gateway and direct engine client. Telemetry cannot prove this.",
      "Any uncertainty closes admission. Recovery requires closing, a full gateway VM change and explicit engine/gateway fencing evidence."
    ]

  defp consequences(_),
    do: [
      "Current owner and dependencies are checked at commit. Restoring topology cannot revive this authority or release engine work."
    ]

  @impl true
  def commit(scope, %{
        payload: %{operation: :resource, fields: fields},
        revision: {expected, membership}
      }) do
    if Resource.membership(fields["resource_key"]) == membership,
      do: after_write(Control.reserve_resource(scope, fields, expected)),
      else: {:error, :deployment_changed}
  end

  def commit(scope, %{payload: %{operation: :close, key: key}, revision: expected}),
    do:
      after_write(
        Control.close_resource(scope, key, expected, "Owner closed admission through Review")
      )

  def commit(scope, %{payload: %{operation: :cancel, id: id}, revision: expected}) do
    with %Run{} = run <- Repo.get(Run, id),
         true <- Runs.fingerprint(run) == expected,
         do: after_write(Runs.cancel(scope, id)),
         else: (_ -> {:error, :stale_revision})
  end

  def commit(scope, %{payload: %{operation: :trial, id: id, origin: origin}, revision: expected}) do
    parent = self()

    with {:ok, _} <- Runs.approve(scope, id, expected, Gateway.revision()),
         {:ok, run} <- Runs.start(scope, id) do
      Commands.after_commit(fn ->
        refresh(parent)

        start_runner(run, origin, parent)
      end)

      {:ok, run}
    end
  end

  def commit(scope, %{
        payload: %{operation: :grant, ids: ids, entrypoint: entrypoint, key: key},
        revision: {expected, fingerprint}
      }) do
    with {:ok, payload} <- Evidence.build(scope, ids, entrypoint),
         true <- Contract.digest(payload) == fingerprint,
         do: after_write(Control.approve(scope, key, payload, 300, expected)),
         else: (
           false -> {:error, :stale_revision}
           error -> error
         )
  end

  def commit(_, _), do: {:error, :invalid_local_qualification}

  @impl true
  def discard(scope, %{payload: %{operation: :trial, id: id}, revision: expected}) do
    case after_write(Runs.discard_proposal(scope, id, expected)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  def discard(_scope, _change), do: :ok

  defp start_runner(run, origin, parent) do
    Task.Supervisor.start_child(Ixway.LocalInference.Tasks, fn ->
      Runner.run(run.id, origin)
      refresh(parent)
    end)
  end

  defp after_write({:ok, _} = result) do
    parent = self()

    Commands.after_commit(fn ->
      Authority.refresh_sync()
      refresh(parent)
    end)

    result
  end

  defp after_write(error), do: error

  defp refresh(parent) do
    Phoenix.LiveView.send_update(parent, ProviderManagerComponent,
      id: "backend-management",
      local_observation_changed: true
    )
  end
end
