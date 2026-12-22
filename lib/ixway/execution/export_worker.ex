defmodule Ixway.Execution.ExportWorker do
  @moduledoc "Asynchronously mirrors accepted structural spans to an optional OTLP/HTTP destination."

  use Oban.Worker, queue: :default, max_attempts: 10, unique: [period: :infinity, fields: [:args]]

  require Logger

  alias Ixway.Execution.{OTLP, Span}
  alias Ixway.Operator.{CredentialDestination, Secrets, Settings}
  alias Ixway.Outbound
  alias Ixway.Repo

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"span_id" => span_id}}) do
    case endpoint() do
      nil ->
        :ok

      endpoint ->
        span = Span |> Repo.get!(span_id) |> Repo.preload([:application, :events])
        export(endpoint, span)
    end
  end

  @doc "Schedules a structural span for export when mirroring is configured."
  @spec enqueue(span_id :: Ecto.UUID.t()) :: :ok
  def enqueue(span_id) do
    if endpoint() do
      case %{span_id: span_id} |> new() |> Oban.insert() do
        {:ok, _job} ->
          :ok

        {:error, _changeset} ->
          telemetry(:enqueue_failed)
          :ok
      end
    else
      :ok
    end

    # Export is a best-effort secondary sink. A broken optional destination or
    # unavailable Oban database must never reject the authoritative local write.
  rescue
    _exception ->
      telemetry(:enqueue_failed)
      :ok
  end

  defp export(endpoint, %Span{} = span) do
    url = String.trim_trailing(endpoint, "/") <> "/v1/traces"
    {headers, vault?} = headers(endpoint)

    # Only a credential chosen in settings is held to https: the deployment's
    # own bearer token keeps going to the collector the deployment named,
    # `http://collector:4318` included. A refusal is deterministic, so it
    # cancels rather than spending ten retries on every span.
    if CredentialDestination.insecure?(url, vault?) do
      telemetry(:insecure_transport)

      reason =
        "execution.export_endpoint uses plain http; the stored export credential is not sent. " <>
          "Use https:// or remove the credential."

      warn(:insecure, reason)
      {:cancel, reason}
    else
      post(url, span, headers)
    end
  end

  defp post(url, span, headers) do
    request =
      Keyword.merge(Outbound.status_options(),
        url: url,
        json: OTLP.export_payload(span),
        headers: headers
      )

    case Req.post(request) do
      {:ok, %{status: status}} when status in 200..299 ->
        telemetry(:ok)
        :ok

      {:ok, %{status: status}} ->
        telemetry(:http_error)
        {:error, "OTLP export returned HTTP #{status}"}

      {:error, reason} ->
        telemetry(:transport_error)
        {:error, reason}
    end
  end

  defp endpoint do
    Settings.value!("execution.export_endpoint")
  end

  # `{headers, vault_credential?}`. The deployment's headers (an
  # `IXWAY_TRACE_EXPORT_BEARER_TOKEN` authorization) go only to the endpoint the
  # deployment named; one changed in settings gets a vault credential or none.
  defp headers(endpoint) do
    configured =
      :ixway
      |> Application.get_env(Ixway.Execution.Export, [])
      |> Keyword.get(:headers, [])
      |> Enum.map(fn
        {name, {:env, variable}} -> {name, System.fetch_env!(variable)}
        {name, {:bearer_env, variable}} -> {name, "Bearer " <> System.fetch_env!(variable)}
        {name, value} -> {name, value}
      end)
      |> deployment_headers(endpoint)

    case Settings.value!("execution.export_bearer_secret") do
      name when is_binary(name) and name != "" ->
        vault_headers(configured, name)

      _unset ->
        {configured, false}
    end
  end

  defp vault_headers(configured, name) do
    case Secrets.fetch_destination(name, "export") do
      {:ok, value} ->
        {List.keystore(configured, "authorization", 0, {"authorization", "Bearer " <> value}),
         true}

      :error ->
        warn(
          {:secret, name},
          "execution.export_bearer_secret #{name} is not a stored trace export credential; " <>
            "no authorization is sent"
        )

        {configured, false}
    end
  end

  defp deployment_headers(headers, endpoint) do
    deployed =
      :ixway |> Application.get_env(Ixway.Execution.Export, []) |> Keyword.get(:endpoint)

    case Settings.resolve("execution.export_endpoint") do
      {:ok, %{source: :store}} when endpoint != deployed ->
        warn(
          {:deployment_headers, endpoint},
          "execution.export_endpoint was changed in settings, so the credential from the " <>
            "deployment environment is not sent to it. Name a stored export secret instead."
        )

        Enum.reject(headers, fn {name, _value} ->
          CredentialDestination.credential_headers?([{name, nil}])
        end)

      _deployment_owned ->
        headers
    end
  end

  # One line per distinct cause a minute: a failing destination is told to the
  # operator without a log line per span.
  @warn_interval_ms 60_000
  defp warn(cause, message) do
    key = {__MODULE__, :warned, cause}
    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(key, nil)

    if is_nil(last) or now - last >= @warn_interval_ms do
      :persistent_term.put(key, now)
      Logger.warning("ixway: " <> message)
    end
  end

  defp telemetry(event),
    do: :telemetry.execute([:ixway, :execution, :export], %{count: 1}, %{event: event})
end
