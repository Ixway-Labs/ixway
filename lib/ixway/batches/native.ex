defmodule Ixway.Batches.Native do
  @moduledoc """
  Explicit native batch admission. Only an operator-enabled direct provider and
  an unrestricted direct-model key may use this lane. Keys governed by defaults,
  mapping consent or profile restrictions remain on the normal gateway lane.
  Deployments with a default policy or active holdout also refuse native work.
  There is no implicit conversion of Economic work into provider-retained work.
  Provider credentials are snapshotted under authenticated encryption so known
  remote work can still be cancelled and reconciled after key/backend removal.
  """
  require Logger

  alias Ixway.Batches.Native.{Anthropic, OpenAI}
  alias Ixway.Dialect.Responses
  alias Ixway.Gateway.{Backend, Budget, ProfileAccess, RateLimit, Registry, StoredResponses}
  alias Ixway.Operator.Settings
  alias Ixway.Pricing
  alias Ixway.Security.Credentials

  @doc "Checks an explicit native execution request and returns no native plan for ordinary gateway work."
  @spec prepare(map(), map()) :: {:ok, map() | nil} | {:error, atom()}
  def prepare(_key, params) when not is_map_key(params, "execution"), do: {:ok, nil}

  def prepare(key, %{"execution" => %{"mode" => "native", "backend" => id} = execution} = params) do
    config =
      get_in(Settings.current_values(["routing.native_batches"]), ["routing.native_batches", id])

    with true <- Map.keys(execution) -- ~w(mode backend) == [],
         true <- ProfileAccess.native_policy_eligible?(key),
         true <- is_map(config),
         {:ok, backend} <- Registry.backend(id),
         true <- supported_backend?(backend, config),
         true <- valid_requests?(params["requests"], backend, config),
         true <- Enum.all?(params["requests"], &(Map.get(&1, "headers", %{}) == %{})),
         true <- owns_stored_state?(key, params["requests"]),
         {:headers, headers} when headers != [] <- Backend.resolve_auth(backend) do
      headers =
        if config["adapter"] == "anthropic",
          do: [{"anthropic-version", "2023-06-01"} | headers],
          else: headers

      {:ok,
       Map.merge(config, %{
         "backend" => id,
         "url" => String.trim_trailing(backend.base_url, "/"),
         "headers" => Map.new(headers)
       })}
    else
      _ -> {:error, :native_batch_not_allowed}
    end
  end

  def prepare(_, _), do: {:error, :invalid_request}

  # These lines go to the provider without passing the gateway, which holds
  # ordinary requests to the same record. Checked again before each create.
  defp owns_stored_state?(key, requests) do
    references =
      for %{"path" => "/v1/responses", "body" => body} <- requests,
          reference <- Responses.stored_references(body),
          do: reference

    if StoredResponses.foreign(references, StoredResponses.owner(key)) do
      Logger.warning("Native batch refused: it names stored state another project created")
      false
    else
      true
    end
  end

  @doc "Rechecks the key and every submitted request against the selected native configuration."
  @spec authorize(map(), [map()], map()) :: :ok | {:error, atom()}
  def authorize(key, requests, config) do
    with :ok <- check(key, requests, config),
         :ok <- rate_limit(key, length(requests)) do
      :ok
    else
      _ -> {:error, :native_admission_refused}
    end
  end

  @doc "Recheck current policy and budget before a remote create without charging admission twice."
  @spec check(map(), [map()], map()) :: :ok | {:error, atom()}
  def check(key, requests, config) do
    with true <- ProfileAccess.native_policy_eligible?(key),
         {:ok, estimate} <- estimate(key, requests, config),
         :ok <- Budget.check(key, estimate),
         do: :ok,
         else: (_ -> {:error, :native_admission_refused})
  end

  defp estimate(key, requests, config) do
    costs =
      Enum.map(requests, fn r ->
        usage = %{
          "input_tokens" => byte_size(Jason.encode!(r["body"])),
          "output_tokens" => output(r["body"]),
          "input_includes_cached" => false
        }

        Pricing.cost(r["body"]["model"], usage, DateTime.utc_now(), config["backend"])
      end)

    if key.budget_usd && Enum.any?(costs, & &1.unpriced) do
      {:error, :unknown_budget_cost}
    else
      estimate =
        Enum.reduce(costs, Decimal.new(0), fn cost, sum ->
          Decimal.add(sum, cost.cost_usd || Decimal.new(0))
        end)

      # Undiscounted byte-upper-bound admission; settlement still uses measured usage.
      {:ok,
       estimate |> Decimal.mult(1_000_000) |> Decimal.round(0, :ceiling) |> Decimal.to_integer()}
    end
  end

  defp rate_limit(key, count) do
    Enum.reduce_while(1..count, :ok, fn _n, :ok ->
      case RateLimit.check_and_admit(key) do
        :ok -> {:cont, :ok}
        _ -> {:halt, {:error, :rate_limited}}
      end
    end)
  end

  @doc "Snapshot credentials used only for redacting provider results."
  @spec secret_values(map()) :: [String.t()]
  def secret_values(config) do
    values =
      for {name, value} <- config["headers"], Credentials.sensitive_header?(name), do: value

    values ++
      Enum.flat_map(values, fn
        "Bearer " <> token -> [token]
        _ -> []
      end)
  end

  @doc "Selects the provider implementation for a validated native configuration."
  @spec adapter(map()) :: module()
  def adapter(%{"adapter" => "anthropic"}), do: Anthropic
  def adapter(%{"adapter" => "openai"}), do: OpenAI

  defp supported_backend?(
         %Backend{
           engine: :cloud,
           credentials: [],
           codex_account_id: nil,
           subscription: nil,
           transport_provider: nil,
           upstream_path: nil,
           api_prefix: nil,
           cost_model: nil
         } = backend,
         config
       ) do
    provider = if config["adapter"] == "anthropic", do: :anthropic, else: :openai
    backend.provider == provider and valid_origin?(URI.parse(backend.base_url || ""))
  end

  defp supported_backend?(_, _), do: false

  defp valid_origin?(uri) do
    uri.scheme == "https" and is_binary(uri.host) and uri.userinfo == nil and
      uri.query == nil and uri.fragment == nil and uri.path in [nil, "", "/"]
  end

  defp valid_requests?(requests, backend, config) do
    paths =
      if config["adapter"] == "anthropic",
        do: ["/v1/messages"],
        else: ["/v1/chat/completions", "/v1/responses"]

    length(Enum.uniq_by(requests, &{&1["path"], &1["body"]["model"]})) == 1 and
      Enum.all?(requests, &valid_request?(&1, paths, backend))
  end

  defp valid_request?(r, paths, backend) do
    model = r["body"]["model"]

    r["path"] in paths and Regex.match?(~r/^[A-Za-z0-9_-]{1,64}$/, r["custom_id"]) and
      model in backend.models and Registry.intent(model) == :error and
      Registry.model_alias(model) == :error and is_integer(output(r["body"])) and
      output(r["body"]) in 1..65_536 and not Map.has_key?(r["body"], "speed")
  end

  defp output(body),
    do: body["max_output_tokens"] || body["max_completion_tokens"] || body["max_tokens"]
end
