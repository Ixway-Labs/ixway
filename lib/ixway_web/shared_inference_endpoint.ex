defmodule IxwayWeb.SharedInferenceEndpoint do
  @moduledoc """
  Public text-chat inference for a trusted composed release. The mTLS destination,
  native key, route, spend and provider credential must agree. The connection
  owner forwards the original bytes after the durable worker confirms its claim.
  """

  @behaviour Plug
  alias Ixway.Egress.{Keepalive, Passthrough, Request, Result}
  alias Ixway.Gateway.{Backend, Keys}
  alias Ixway.JSON.Object

  alias Ixway.SharedRuntime.{
    Context,
    InferencePolicy,
    InferenceService,
    InferenceSettlement,
    InferenceSlots,
    InferenceWorker,
    KeyAuthority
  }

  alias IxwayWeb.{MachineApi, SharedInferenceManagement, SharedRuntimeIngress}
  alias Plug.Conn

  @path "/v1/chat/completions"
  @max_bytes 1_048_576

  @impl true
  def init(runtime), do: runtime

  @impl true
  def call(
        %{scheme: :https, method: "POST", request_path: @path, query_string: ""} = conn,
        runtime
      ) do
    SharedRuntimeIngress.call(conn, runtime.adapter, :gateway_inference, &admit(&1, runtime))
  end

  def call(conn, runtime), do: SharedInferenceManagement.call(conn, runtime)

  defp admit(conn, %{adapter: adapter, cell_id: cell, boot_id: boot}) do
    with {:ok, %Context{cell_id: ^cell, boot_id: ^boot} = ctx} <- Context.current(adapter),
         {:ok, hash} <- credential_hash(conn),
         {:ok, {key, route}} <- KeyAuthority.inference(hash),
         true <- ctx.actor == {:gateway_key, key.key_id, key.credential_version},
         {:ok, client_id} <- request_id(conn) do
      id = InferencePolicy.request_id(ctx.tenant_id, client_id)
      conn = Conn.register_before_send(conn, &Conn.put_resp_header(&1, "x-ixway-request-id", id))
      key = Map.put(key, :database_lineage, InferenceSlots.lineage())
      work = %{adapter: adapter, context: ctx, hash: hash, admission: key, route: route, id: id}
      take_slot(conn, work)
    else
      {:error, reason} -> reject(conn, reason)
      _ -> reject(conn, :unauthenticated)
    end
  end

  defp take_slot(conn, work) do
    case InferenceSlots.within(work.context.tenant_id, &read(conn, Map.put(work, :slot, &1))) do
      {:error, reason} -> reject(conn, reason)
      latest -> latest
    end
  end

  defp credential_hash(conn) do
    case Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) in 1..1024 -> {:ok, Keys.hash_token(token)}
      _ -> {:error, :unauthenticated}
    end
  end

  defp request_id(conn) do
    with [id] when byte_size(id) == 36 <- Conn.get_req_header(conn, "idempotency-key"),
         {:ok, ^id} <- Ecto.UUID.cast(id) do
      {:ok, id}
    else
      _ -> {:error, :request_id_required}
    end
  end

  defp read(conn, authority) do
    case Conn.read_body(conn, length: @max_bytes, read_length: 64_000, read_timeout: 5_000) do
      {:ok, raw, latest} when byte_size(raw) in 1..@max_bytes ->
        authorize(latest, raw, authority)

      {:ok, _, latest} ->
        reject(latest, :invalid_request)

      {:more, _, latest} ->
        MachineApi.reject(latest, 413, "The request exceeds the shared inference limit.")

      {:error, _} ->
        reject(conn, :invalid_request)
    end
  end

  defp authorize(
         conn,
         raw,
         %{adapter: adapter, context: ctx, admission: admission, route: route} = work
       ) do
    with {:ok, body} <- Object.decode_unique(raw),
         {:ok, model, output, stream} <- text_request(body),
         :ok <- InferencePolicy.admit(route, model, byte_size(raw), output),
         :ok <- current(work.hash, admission, route.id),
         {:ok, entitlement} <- entitlement(work),
         {:ok, provider, token} <- provider(adapter, ctx, route),
         :ok <-
           InferenceWorker.claim(adapter, ctx, admission, work.id, route, byte_size(raw), output),
         check = fn -> delivery(work, provider, entitlement) end,
         :ok <- check.() do
      request = %Request{
        method: "POST",
        url: route.origin <> @path,
        headers: [
          {"authorization", "Bearer " <> token},
          {"content-type", "application/json"},
          {"accept-encoding", "identity"}
        ],
        body: raw,
        backend: %Backend{id: route.backend, dialect: :openai_chat, base_url: route.origin},
        stream: stream,
        ingress_dialect: :openai_chat
      }

      relay(conn, request, check, work)
    else
      {:error, reason} -> reject(conn, reason)
    end
  end

  defp delivery(work, provider, entitlement) do
    with :ok <- current(work.hash, work.admission, work.route.id),
         :ok <- Context.validate(work.adapter, entitlement),
         do: Context.validate(work.adapter, provider)
  end

  defp entitlement(%{admission: %{custody: %{mode: "standalone"}}, context: ctx}), do: {:ok, ctx}

  defp entitlement(%{admission: key, context: ctx, adapter: adapter}) do
    expected =
      case key.custody do
        %{mode: "managed", kind: "system"} ->
          {:managed_system, key.key_id, key.credential_version}

        %{mode: "managed", kind: kind, subject: id, generation: gen}
        when kind in ["personal", "service"] and is_integer(gen) and gen > 0 ->
          {:managed_member, id, gen}

        _ ->
          nil
      end

    with true <- is_tuple(expected),
         {:ok, %Context{actor: ^expected} = proof} <-
           Context.resolve(
             adapter,
             {:managed_key_eligibility, ctx, key.key_id, expected},
             :managed_key_eligibility
           ),
         true <-
           Context.scope_key(proof) == Context.scope_key(ctx) and proof.audience == ctx.audience do
      {:ok, proof}
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp current(hash, admission, route_id) do
    key = Map.delete(admission, :database_lineage)

    case KeyAuthority.inference(hash) do
      {:ok, {^key, %{id: ^route_id}}} -> :ok
      _ -> {:error, :unauthenticated}
    end
  end

  defp provider(adapter, ctx, route) do
    with {:ok,
          %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: path}}
         when is_binary(host) and host != "" and path in [nil, ""] <- URI.new(route.origin),
         {:ok, proof} <-
           Context.resolve(
             adapter,
             {:provider_credential, ctx, route.id, route.origin, route.credential_ref},
             :provider_credential
           ),
         true <-
           Context.scope_key(proof) == Context.scope_key(ctx) and proof.audience == route.origin,
         {:provider_credential, ref, _} when ref == route.credential_ref <- proof.actor,
         {:ok, token} when is_binary(token) and byte_size(token) in 1..8192 <-
           adapter.provider_credential(proof, route.id, route.credential_ref),
         true <- Regex.match?(~r/\A[!-~]+\z/, token) do
      {:ok, proof, token}
    else
      _ -> {:error, :credential_unavailable}
    end
  end

  @text_fields ~w(model messages max_tokens max_completion_tokens stream stream_options temperature top_p)
  defp text_request(%{"model" => model, "messages" => [_ | _] = messages} = body)
       when is_binary(model) do
    caps = Map.take(body, ~w(max_tokens max_completion_tokens)) |> Map.values()

    with [output] when is_integer(output) and output in 1..1_000_000 <- caps,
         true <- Map.keys(body) -- @text_fields == [] and Enum.all?(messages, &text_message?/1),
         stream when is_boolean(stream) <- Map.get(body, "stream", false),
         true <-
           Map.get(body, "stream_options") in [
             nil,
             %{"include_usage" => true},
             %{"include_usage" => false}
           ] do
      {:ok, model, output, stream}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp text_request(_), do: {:error, :invalid_request}

  defp text_message?(%{"role" => role, "content" => text} = msg),
    do: role in ~w(developer system user assistant) and is_binary(text) and map_size(msg) == 2

  defp text_message?(_), do: false

  defp relay(conn, request, check, work) do
    at = DateTime.utc_now()

    transport = %{
      pool: InferenceService.Finch,
      checkout_ms: 1_000,
      copy_limit: @max_bytes,
      timings: false,
      keepalive_ms: if(request.stream, do: 15_000),
      delivery_check: check
    }

    case Passthrough.execute(request, conn, transport) do
      {status, latest, %Result{upstream_dropped: false} = result}
      when status in [:ok, :upstream_error] ->
        prepared =
          InferenceSettlement.prepare(
            work.admission,
            work.route,
            work.id,
            request.stream,
            at,
            result,
            status
          )

        case InferenceWorker.settle(
               work.slot,
               {work.adapter, work.context, work.admission, work.id, prepared}
             ) do
          {:ok, _receipt} -> deliver(status, latest, result, check)
          {:error, _} -> reject(latest, :custody_unavailable)
        end

      {:error, latest, :authority_revoked} ->
        reject(latest, :unauthenticated)

      {_, latest, _} ->
        reject(latest, :outcome_unknown)
    end
  end

  defp deliver(:ok, latest, _, _), do: latest

  defp deliver(:upstream_error, latest, result, check) do
    cond do
      check.() != :ok ->
        reject(latest, :unauthenticated)

      result.copy_truncated ->
        reject(latest, :outcome_unknown)

      Keepalive.committed_dialect(latest) ->
        Keepalive.error_frame(latest, result.body)

      true ->
        send_provider_error(Passthrough.copy_response_headers(latest, result.headers), result)
    end
  end

  # Errors may come from a provider's HTML front door. Carry the original
  # bytes and status, including encoded bodies, under a passive media type.
  defp send_provider_error(conn, result) do
    with [content_type] <- Conn.get_resp_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Conn.Utils.content_type(content_type) do
      conn
      |> Conn.put_resp_content_type("application/json", nil)
      |> Conn.send_resp(result.http_status, result.body)
    else
      _ ->
        conn
        |> Conn.put_resp_content_type("application/octet-stream", nil)
        |> Conn.send_resp(result.http_status, result.body)
    end
  end

  defp reject(conn, reason) do
    {status, message} = error(reason)

    cond do
      Keepalive.committed_dialect(conn) ->
        Keepalive.error_frame(conn, MachineApi.error_body(@path, status, message))

      conn.state in [:sent, :chunked] ->
        conn

      true ->
        MachineApi.reject(conn, status, message)
    end
  end

  defp error(:unauthenticated), do: {401, "Supply a current tenant credential."}
  defp error(:request_id_required), do: {400, "Supply a canonical UUID in Idempotency-Key."}

  defp error(reason) when reason in [:invalid_request, :invalid_json],
    do: {400, "Supply a bounded text chat request with one output token limit."}

  defp error(:route_denied), do: {403, "The assigned route does not permit this request."}
  defp error(:allowance_exhausted), do: {429, "The request exceeds its current allocation."}
  defp error(:capacity), do: {429, "Tenant inference capacity is in use."}

  defp error(:dispatch_not_granted),
    do: {409, "This request has already been accepted or its allocation changed."}

  defp error(:outcome_unknown),
    do: {502, "The provider outcome is unknown. Retain the original request ID."}

  defp error(_),
    do: {503, "Current tenant inference authority or durable evidence is unavailable."}
end
