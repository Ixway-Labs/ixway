defmodule Ixway.SystemOne.Inference do
  @moduledoc """
  Public, key-authorized typed inference. Hosted Jev and compatible endpoints
  share the same ReqLLM evaluation client; requests never publish internal routing evidence.
  Each call is one attempt and settles through Observe under its originating key.
  """
  alias Ixway.Economics.{Quotes, Tariffs}
  alias Ixway.Egress.{Pump, StreamEnd}
  alias Ixway.Gateway.BillingPolicy
  alias Ixway.Gateway.{Budget, RateLimit, RoutingDecision}
  alias Ixway.ManagedAuthority.Requests
  alias Ixway.Routing.Intelligence.{Billing, Client, Config, QuestionSet}
  alias Ixway.SystemOne.Admission

  @doc "Lists typed inference models the key can use."
  @spec models(key :: map()) :: list()
  def models(key) do
    Config.profiles()
    |> Enum.filter(fn {_name, p} -> allowed?(key, p) end)
    |> Enum.group_by(fn {_name, p} -> p["model"] end)
    |> Enum.flat_map(fn
      {_model, [{name, p}]} -> [model(name, p, key)]
      _ -> []
    end)
    |> Enum.sort_by(& &1["id"])
  end

  defp model(name, p, key) do
    target = target(name, p)

    tariff =
      case Tariffs.fetch(target, DateTime.utc_now(), BillingPolicy.scope(key)) do
        {:ok, t} -> t
        _ -> nil
      end

    %{
      "id" => p["model"],
      "protocol" => "system-one/v1",
      "endpoint" => "/v1/systemone",
      "question_types" => ~w(noul choice score),
      "streaming" => false,
      "residency" => p["residency"],
      "revision" => Config.fingerprint(p),
      "max_request_bytes" => p["max_request_bytes"],
      "max_questions" => 128,
      "tariff" => tariff,
      "quote_url" => "/v1/ixway/quotes"
    }
  end

  @doc "Resolves a requested model to an authorized inference profile."
  @spec profile(key :: map(), model :: term()) :: {:ok, String.t(), map()} | {:error, atom()}
  def profile(key, model) do
    case Enum.filter(Config.profiles(), fn {_, p} -> allowed?(key, p) and p["model"] == model end) do
      [{name, p}] -> {:ok, name, p}
      _ -> {:error, :profile_forbidden}
    end
  end

  @doc "Validates a request and resolves a permitted execution plan before dispatch."
  @spec preview(key :: map(), body :: map()) :: {:ok, map()} | {:error, atom()}
  def preview(key, body) do
    with {:ok, name, p} <- profile(key, body["model"]),
         {:ok, _questions} <- prepare(body, p) do
      target = target(name, p)

      decision = %RoutingDecision{
        decision_id: Ecto.UUID.generate(),
        requested_model: p["model"],
        resolved_via: :explicit,
        reason: :system_one,
        selected: target,
        candidates: [target]
      }

      {:ok, %{decision: Tariffs.capture(decision, body, key), profile: p, name: name}}
    end
  end

  @doc "Runs the admitted plan and records the outcome against the gateway request."
  @spec execute(key :: map(), body :: map(), plan :: map(), id :: binary(), capture :: map()) ::
          {:ok, map()} | {:error, atom() | tuple()}
  def execute(key, body, plan, id, capture) do
    case Requests.run(key, fn ->
           execute_admitted(key, body, plan, id, capture)
         end) do
      {:ok, result} -> result
      {:error, :authority_unavailable} -> {:error, {:gateway_cut, :authority_unavailable}}
      :error -> {:error, {:gateway_cut, :authority_revoked}}
    end
  end

  defp execute_admitted(key, body, plan, id, capture) do
    p = plan.profile
    estimated = Quotes.economics(plan.decision.candidates, body, key)["cost"]["amount"]

    micro =
      if estimated,
        do:
          estimated
          |> Decimal.new()
          |> Decimal.mult(1_000_000)
          |> Decimal.round(0, :ceiling)
          |> Decimal.to_integer(),
        else: 0

    profile_key = %{
      key
      | id: "system-one-api:" <> plan.name,
        rpm_limit: p["calls_per_minute"],
        tpm_limit: nil
    }

    with {:ok, name, current} <- profile(key, body["model"]),
         true <- name == plan.name and current == p and Quotes.current?(plan.decision, key),
         {:ok, questions} <- prepare(body, p),
         :ok <- RateLimit.check_and_admit(key),
         :ok <- RateLimit.check_and_admit(profile_key),
         :ok <- Budget.check(key, micro),
         {:ok, lease} <- Admission.acquire(plan.name, p["max_concurrent"]) do
      try do
        started = DateTime.utc_now()
        clock = System.monotonic_time()

        result = evaluate(p, body["state"], questions)

        Ixway.Metrics.observe(
          "ixway_system_one_api_seconds",
          [stage: "provider"],
          System.convert_time_unit(System.monotonic_time() - clock, :native, :microsecond) /
            1_000_000
        )

        settle(key, plan, id, started, result, capture)

        case result do
          {:ok, response} -> {:ok, Map.take(response, ~w(model answers usage))}
          {:error, {:gateway_cut, _}} = error -> error
          _ -> {:error, :upstream_unavailable}
        end
      after
        Admission.release(lease)
      end
    else
      false -> {:error, :stale_quote}
      {:error, reason} -> {:error, reason}
    end
  end

  defp evaluate(profile, state, questions) do
    case Pump.run(fn -> Client.evaluate(profile, state, questions) end) do
      {:ok, result} -> result
      {:cut, reason} -> {:error, {:gateway_cut, StreamEnd.cancellation_reason(reason)}}
    end
  end

  @doc "Checks and normalizes the typed request for the selected profile."
  @spec prepare(body :: term(), profile :: map()) :: {:ok, map()} | {:error, atom()}
  def prepare(body, p) when is_map(body) do
    with true <- Map.keys(body) -- ~w(model state questions) == [],
         true <- is_binary(body["state"]) or is_map(body["state"]) or is_list(body["state"]),
         questions when is_map(questions) and map_size(questions) in 1..128 <- body["questions"],
         true <- Enum.all?(Map.keys(questions), &(is_binary(&1) and byte_size(&1) in 1..128)),
         true <- byte_size(Jason.encode!(body)) <= p["max_request_bytes"],
         {:ok, prepared} <- QuestionSet.prepare(questions) do
      {:ok, prepared}
    else
      _ -> {:error, :invalid_request}
    end
  end

  def prepare(_, _), do: {:error, :invalid_request}

  defp settle(key, plan, id, started, result, capture) do
    response =
      case result do
        {:ok, r} -> r
        _ -> %{}
      end

    t = plan.decision.selected
    decision = %{plan.decision | attempts: [%{target: t, outcome: :relayed}]}
    {status, http_status, error, interrupted} = outcome(result)

    Ixway.Observe.emit(%Ixway.Observe.Envelope{
      key: %{key | raw_capture: false},
      ingress_dialect: :system_one,
      egress_path: :system_one,
      auth_mode: :virtual_key,
      method: "POST",
      path: "/v1/systemone",
      requested_at: started,
      upstream_started_at: started,
      completed_at: DateTime.utc_now(),
      request_ids: %{ours: id, upstream: response["request_id"]},
      requested_model: t.model,
      resolved_model: response["model"],
      backend_id: t.backend,
      status: status,
      http_status: http_status,
      stream: false,
      interrupted: interrupted,
      error: error,
      usage_override: Billing.normalize_usage(response["usage"]),
      session: capture,
      request_body: nil,
      response_body: nil,
      routing_decision: decision
    })
  end

  defp outcome({:ok, _}), do: {:ok, 200, nil, false}

  defp outcome({:error, {:gateway_cut, reason}}) do
    {status, _, _} = cancellation(reason)
    {:gateway_error, status, %{type: to_string(reason)}, true}
  end

  defp outcome(_), do: {:upstream_error, 502, %{type: "system_one_failed"}, false}

  @doc "Cancellation in the typed API's own error vocabulary."
  @spec cancellation(reason :: term()) ::
          {403, :forbidden, String.t()}
          | {504, :timeout, String.t()}
          | {503, :unavailable, String.t()}
  def cancellation(reason) do
    {_, message} = StreamEnd.cancellation_error(reason)

    case reason do
      :authority_revoked -> {403, :forbidden, message}
      :request_deadline -> {504, :timeout, message}
      _ -> {503, :unavailable, message}
    end
  end

  defp target(name, p), do: %{backend: "system_one:" <> name, model: p["model"]}

  defp allowed?(key, p),
    do:
      p["enabled"] and p["api_enabled"] == true and key.role == nil and
        key.id in (p["api_key_ids"] || [])
end
