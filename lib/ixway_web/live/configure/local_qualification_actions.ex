defmodule IxwayWeb.Configure.LocalQualificationActions do
  @moduledoc false
  import Ecto.Query
  import Phoenix.LiveView, only: [put_flash: 3]
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Gateway.Qualification.Contract
  alias Ixway.LocalInference.{Control, Evidence, Grant, Resource, Run, Runs}
  alias Ixway.Repo
  alias IxwayWeb.Configure.{LocalQualificationChange, Review, Save}
  alias IxwayWeb.Plugs.Gateway

  @doc "Checks ownership and stages a local qualification command for review."
  @spec handle(event :: String.t(), params :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle(event, params, socket) do
    result =
      with :ok <- Control.owner(socket.assigns.current_scope),
           do: prepare(event, params, socket.assigns.current_scope)

    case result do
      {:ok, change} ->
        {:noreply, Review.stage_object(socket, change)}

      {:error, reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Local qualification was not staged: #{Save.describe_failure(reason)}."
         )}
    end
  end

  defp prepare("stage_local_resource", %{"local" => params}, _scope) do
    with true <- params["fence_confirmed"] == "true",
         {:ok, backend} <- Registry.backend(params["backend"]),
         true <- backend.resource_authority == :qualified_v1 do
      key = Backend.capacity_key(backend)
      resource = Repo.get(Resource, key)

      fields =
        Map.take(params, ~w(proof_ref gateway_fence_ref engine_fence_ref))
        |> Map.merge(%{
          "resource_key" => key,
          "capacity" => 1,
          "direct_work" => "exclusive",
          "cancellation" => "retain_uncertain",
          "max_request_bytes" => 4096,
          "max_output_tokens" => 256,
          "context_tokens" => 4096,
          "template_reserve_tokens" => 512,
          "dialects" => ["openai_chat"],
          "fence_confirmed" => true
        })

      {:ok,
       LocalQualificationChange.change(
         :resource,
         %{fields: fields},
         {resource && resource.generation, Resource.membership(key)}
       )}
    else
      _ -> {:error, :exclusive_resource_assertion_required}
    end
  end

  defp prepare("stage_local_trial", %{"local" => params}, scope) do
    origin = params["origin"]

    with true <- origin?(origin),
         {:ok, id} <- Ecto.UUID.cast(params["deployment"]),
         {:ok, run} <-
           Runs.propose(
             scope,
             id,
             %{
               "split" => params["split"],
               "retain_artifacts" => params["retain_artifacts"] == "true",
               "assurance_basis" => "immutable_deployment",
               "assurance_ref" => params["assurance_ref"]
             },
             Gateway.revision()
           ) do
      {:ok,
       LocalQualificationChange.change(
         :trial,
         %{
           id: run.id,
           origin: origin,
           summary:
             Map.take(run.payload, ~w(backend model split max_seconds assurance_ref))
             |> Map.put("resource_key", run.resource_key)
             |> Map.put("resource_generation", run.resource_generation)
         },
         Runs.fingerprint(run)
       )}
    else
      false -> {:error, :same_node_loopback_required}
      :error -> {:error, :invalid_local_qualification}
      error -> error
    end
  end

  defp prepare("stage_local_grant", %{"local" => params}, scope) do
    ids = [params["development"], params["confirmation"]]

    with {:ok, key} <- Ecto.UUID.cast(params["key"]),
         {:ok, payload} <- Evidence.build(scope, ids, params["entrypoint"]) do
      current =
        Repo.one(
          from g in Grant,
            where:
              g.key_id == ^key and is_nil(g.withdrawn_at) and g.expires_at > ^DateTime.utc_now(),
            order_by: [desc: g.inserted_at],
            limit: 1
        )

      revision = {if(current, do: current.id, else: :new), Contract.digest(payload)}

      {:ok,
       LocalQualificationChange.change(
         :grant,
         %{ids: ids, key: key, entrypoint: params["entrypoint"]},
         revision
       )}
    else
      :error -> {:error, :qualified_credential_required}
      error -> error
    end
  end

  defp prepare("stage_local_close", %{"backend" => id}, _scope) do
    with {:ok, backend} <- Registry.backend(id),
         %Resource{} = resource <- Repo.get(Resource, Backend.capacity_key(backend)) do
      {:ok, LocalQualificationChange.change(:close, %{key: resource.key}, resource.generation)}
    else
      _ -> {:error, :resource_not_qualified}
    end
  end

  defp prepare("stage_local_cancel", %{"id" => id}, _scope) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Run{} = run <- Repo.get(Run, id),
         do: {:ok, LocalQualificationChange.change(:cancel, %{id: id}, Runs.fingerprint(run))},
         else: (_ -> {:error, :trial_not_admitted})
  end

  defp prepare(_, _, _), do: {:error, :invalid_local_qualification}

  defp origin?(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %{scheme: "http", host: host, path: path, userinfo: nil, query: nil, fragment: nil}}
      when host in ["127.0.0.1", "::1"] and path in [nil, "", "/"] ->
        true

      _ ->
        false
    end
  end

  defp origin?(_), do: false
end
