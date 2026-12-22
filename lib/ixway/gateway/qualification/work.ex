defmodule Ixway.Gateway.Qualification.Work do
  @moduledoc """
  Serial physical-domain custody, independent of gateway request-slot counters.

  Explicit `resource_authority: :qualified_v1` opts every alias and credential into the same
  boot-fenced preallocation. Missing authority refuses rather than treating a
  cold runtime as unprotected. Only a qualified normal engine terminal releases
  a work hold. Socket closure, TTL and owner-process death retain uncertainty.
  """
  alias Ixway.Dialect.SSE
  alias Ixway.Egress.Result
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Qualification.{Authority, Contract}

  @doc "Checks whether the backend requires qualified physical resource authority."
  @spec protected?(map()) :: boolean()
  def protected?(backend),
    do: Map.get(backend, :resource_authority) == :qualified_v1

  @doc "Checks the request against the protected backend's physical admission contract."
  @spec check(map(), map()) :: :ok | {:error, atom()}
  def check(backend, context) do
    if protected?(backend) do
      with true <- native_backend?(backend) and backend.dialect == context.dialect_id,
           true <- protocol_headers?(context.conn.req_headers),
           {:ok, resource} <- Authority.resource(Backend.capacity_key(backend)),
           nil <-
             Contract.resource_exclusion(resource.payload, %{
               facts: context.request_facts,
               body: context.parsed,
               kind: context.kind,
               dialect: context.dialect_id,
               input_bytes: max(byte_size(context.raw_body), byte_size(context.forwarded_body))
             }) do
        :ok
      else
        false -> {:error, :physical_protocol_unqualified}
        {:error, reason} -> {:error, reason}
        reason -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp protocol_headers?(headers),
    do: Enum.all?(headers, fn {name, _} -> name not in ~w(openai-beta anthropic-beta) end)

  @doc "Tests whether the deployment can serve the qualified native Chat protocol."
  @spec native_backend?(map()) :: boolean()
  def native_backend?(backend) do
    backend.dialect == :openai_chat and backend.provider == nil and
      backend.transport_provider == nil and backend.auth == :none and
      backend.credentials == [] and backend.codex_account_id == nil and
      backend.subscription == nil
  end

  @doc "Claims physical work before dispatch, returning no hold for an unprotected backend."
  @spec acquire(map(), map()) :: {:ok, term()} | {:error, atom()}
  def acquire(backend, context) do
    if protected?(backend) do
      with :ok <- check(backend, context),
           {:ok, resource} <- Authority.resource(Backend.capacity_key(backend)),
           do:
             Authority.acquire_work(
               resource.key,
               resource.generation,
               context.request_id,
               trial_claim(context)
             )
    else
      {:ok, nil}
    end
  end

  defp trial_claim(context) do
    case context.decision.feature_values[:qualification] do
      %{trial: %{run_id: id, nonce: nonce}} ->
        %{
          key_id: context.key.id,
          run_id: id,
          nonce: nonce,
          request_digest: Contract.request_digest(context.parsed)
        }

      _ ->
        nil
    end
  end

  @doc "Reports completion evidence for a hold, retaining custody when the engine outcome is uncertain."
  @spec finish(term(), term(), boolean(), atom()) :: map() | nil
  def finish(nil, _outcome, _stream, _dialect), do: nil

  def finish(lease, outcome, stream, dialect) do
    release = completion(outcome, stream, dialect)
    :ok = Authority.finish_work(lease, release)
    Map.drop(lease, [:lease]) |> Map.merge(%{engine_release: release, custody: :accepted})
  catch
    :exit, _reason ->
      Map.drop(lease, [:lease])
      |> Map.merge(%{engine_release: completion(outcome, stream, dialect), custody: :unavailable})
  end

  @doc "Classifies the egress outcome by whether dispatch or normal engine completion can be established."
  @spec completion(term(), boolean(), atom()) :: :completed | :not_dispatched | :uncertain
  def completion({kind, _reason}, _stream, _dialect) when kind in [:capacity_error, :auth_error],
    do: :not_dispatched

  def completion({:ok, _conn, %Result{} = result}, stream, dialect) do
    if normal?(result) and terminal?(result.body, stream, dialect),
      do: :completed,
      else: :uncertain
  end

  def completion(_outcome, _stream, _dialect), do: :uncertain

  defp normal?(result) do
    result.http_status in 200..299 and is_nil(result.error) and
      not (result.client_closed or result.upstream_dropped or result.gateway_cut or
             result.copy_truncated)
  end

  defp terminal?(body, stream, dialect) when is_binary(body) and byte_size(body) <= 1_048_576 do
    if stream, do: stream_terminal?(body, dialect), else: buffered_terminal?(body, dialect)
  end

  defp terminal?(_body, _stream, _dialect), do: false

  defp buffered_terminal?(body, dialect) do
    case {dialect, Jason.decode(body)} do
      {:openai_chat, {:ok, %{"choices" => [choice]}}} ->
        choice["finish_reason"] in ["stop", "length", "tool_calls"]

      {:anthropic, {:ok, %{"stop_reason" => reason}}} ->
        reason in ["end_turn", "max_tokens", "stop_sequence", "tool_use"]

      _ ->
        false
    end
  end

  # A physical release also requires the provider's own terminal payload.
  defp stream_terminal?(body, :openai_chat),
    do: SSE.any_complete?(body, ["[DONE]"], &(&1.event == nil and &1.data == "[DONE]"))

  defp stream_terminal?(body, :anthropic) do
    SSE.any_complete?(body, ["message_stop"], fn event ->
      event.event == "message_stop" and
        match?({:ok, %{"type" => "message_stop"}}, Jason.decode(event.data))
    end)
  end

  defp stream_terminal?(_, _), do: false
end
