defmodule Ixway.Economics.Tariffs do
  @moduledoc "Effective tariffs from approved agreements, financial documents and self-hosted settings."
  alias Ixway.Billing.Authority
  alias Ixway.Economics.Tariff
  alias Ixway.Gateway.BillingPolicy
  alias Ixway.Gateway.Registry
  alias Ixway.Operator.Settings
  alias Ixway.Routing.Intelligence.Config

  @setting "pricing.tariffs"
  @doc "Returns the operator setting that stores standalone route prices."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "Combines approved prices with active agreement overrides and any eligible standalone settings."
  @spec all(String.t()) :: map()
  def all(scope \\ BillingPolicy.scope(nil)) do
    approved = BillingPolicy.get(scope)["tariffs"] || %{}

    approved =
      case BillingPolicy.agreement(scope) do
        nil ->
          approved

        agreement ->
          Map.merge(
            approved,
            Map.new(agreement["body"]["actual_tariffs"], fn {route, doc} ->
              {route, doc["body"]["tariff"]}
            end)
          )
      end

    if Authority.hosted?(), do: approved, else: Map.merge(Settings.value!(@setting), approved)
  end

  @doc "Returns the canonical identifier for a backend and model pair."
  @spec key(target :: map()) :: String.t()
  def key(target), do: Config.target_id(target)

  @doc "Formats a route target or its stored key for display."
  @spec label(map() | String.t()) :: String.t()
  def label(target) when is_map(target),
    do: (target[:backend] || target["backend"]) <> "/" <> (target[:model] || target["model"])

  def label(key) when is_binary(key) do
    case Jason.decode(key) do
      {:ok, [backend, model]} -> backend <> "/" <> model
      _ -> key
    end
  end

  @doc "Returns the effective tariff for an eligible route at a given instant in the selected scope."
  @spec fetch(map(), DateTime.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def fetch(target, now \\ DateTime.utc_now(), scope \\ BillingPolicy.scope(nil)) do
    with :ok <- eligible(target), do: active_tariff(all(scope)[key(target)], now)
  end

  defp active_tariff(nil, _), do: {:error, :tariff_missing}

  defp active_tariff(tariff, now),
    do: if(Tariff.active?(tariff, now), do: {:ok, tariff}, else: {:error, :tariff_expired})

  defp eligible(target) do
    case Registry.dispatch_backend(target[:backend] || target["backend"]) do
      {:ok, %{auth: :client_passthrough}} ->
        {:error, :client_credential_price_unknown}

      {:ok, %{subscription: subscription}} when not is_nil(subscription) ->
        {:error, :subscription_cost_basis}

      {:ok, %{cost_model: model}} when is_map(model) ->
        {:error, :local_cost_basis}

      {:ok, %{engine: :ollama}} ->
        {:error, :local_cost_basis}

      _ ->
        :ok
    end
  end

  @doc "Validates the size and entries of a standalone route price map."
  @spec validate(value :: term()) :: {:ok, map()} | {:error, String.t()}
  def validate(value) when is_map(value) and map_size(value) <= 256 do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, tariff}, {:ok, acc} ->
      with true <- is_binary(key) and byte_size(key) in 3..512 and is_map(tariff),
           {:ok, [backend, model]} <- Jason.decode(key),
           true <-
             is_binary(backend) and is_binary(model) and
               key == Config.target_id(%{backend: backend, model: model}),
           {:ok, normalized} <- Tariff.normalize(Map.delete(tariff, "revision")) do
        {:cont, {:ok, Map.put(acc, key, normalized)}}
      else
        _ -> {:halt, {:error, "Invalid route price document"}}
      end
    end)
  end

  def validate(_), do: {:error, "At most 256 route prices are allowed"}

  @doc "Stores a validated local route price with the actor responsible for the change."
  @spec save(target :: map(), tariff :: map(), actor :: binary()) ::
          {:ok, term()} | {:error, term()}
  def save(target, tariff, actor) do
    with :ok <- Authority.legacy_write(), do: save_local(target, tariff, actor)
  end

  defp save_local(target, tariff, actor) do
    Ixway.Repo.transaction(fn ->
      Ixway.Repo.query!("SELECT pg_advisory_xact_lock(81473, 124)")

      stored =
        case Ixway.Repo.get(Ixway.Operator.Setting, @setting) do
          %{value: %{"value" => value}} -> value
          _ -> all()
        end

      case Settings.persist(@setting, Map.put(stored, key(target), tariff), actor, "route_tariff") do
        {:ok, setting} -> setting
        {:error, reason} -> Ixway.Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, setting} ->
        Settings.publish(setting)
        {:ok, setting}

      error ->
        error
    end
  end

  @doc "Removes a local route price at its reviewed revision; settled requests keep their captured price."
  @spec delete_checked(
          scope :: Ixway.Accounts.Scope.t() | nil,
          target :: map(),
          expected :: String.t()
        ) :: {:ok, term()} | {:error, term()}
  def delete_checked(scope, target, expected) when is_binary(expected) do
    Ixway.Access.with_authority(scope, :configure_pricing, nil, fn ->
      with :ok <- Authority.legacy_write() do
        delete_local(target, expected, scope.user && scope.user.id)
      end
    end)
  end

  def delete_checked(_scope, _target, _expected), do: {:error, :stale_revision}

  defp delete_local(target, expected, actor) do
    Ixway.Repo.transaction(fn ->
      Ixway.Repo.query!("SELECT pg_advisory_xact_lock(81473, 124)")

      stored =
        case Ixway.Repo.get(Ixway.Operator.Setting, @setting) do
          %{value: %{"value" => value}} -> value
          _ -> Settings.value!(@setting)
        end

      current = stored[key(target)]

      if is_nil(current) or current["revision"] != expected,
        do: Ixway.Repo.rollback(:stale_revision)

      case Settings.persist(@setting, Map.delete(stored, key(target)), actor, "route_tariff") do
        {:ok, setting} -> setting
        {:error, reason} -> Ixway.Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, setting} ->
        Settings.publish(setting)
        {:ok, setting}

      error ->
        error
    end
  end

  @doc "Extracts the service tier, region, API and coverage terms used to price a request."
  @spec terms(body :: map()) :: map()
  def terms(body),
    do: %{
      "service_tier" => body["service_tier"] || "standard",
      "api" => "interactive",
      "region" => body["inference_geo"] || "default",
      "request_coverage" => request_coverage?(body)
    }

  @doc "Whether the supported tariff vocabulary can cover this request's entire charge."
  @spec request_coverage?(map()) :: boolean()
  def request_coverage?(%{"context_management" => _}), do: false

  def request_coverage?(%{"questions" => questions, "state" => _}) when is_map(questions),
    do: true

  def request_coverage?(body) do
    # Requested processing modes may be downgraded or changed upstream. Until
    # billed-mode evidence survives both egress paths, these remain estimates.
    body["service_tier"] in [nil, "standard"] and not Map.has_key?(body, "speed") and
      Map.get(body, "tools", []) == [] and
      not Enum.any?(~w(audio image modalities web_search_options), &Map.has_key?(body, &1)) and
      text_only?(body["messages"] || body["input"] || body["prompt"])
  end

  defp text_only?(s) when is_binary(s), do: true

  defp text_only?(xs) when is_list(xs),
    do:
      Enum.all?(xs, fn
        %{"content" => s} when is_binary(s) ->
          true

        %{"content" => blocks} when is_list(blocks) ->
          Enum.all?(blocks, &match?(%{"type" => "text", "text" => t} when is_binary(t), &1))

        _ ->
          false
      end)

  defp text_only?(_), do: false

  @doc "Attaches the applicable agreement and the candidates’ tariff evidence to the decision."
  @spec capture(map(), map(), map() | nil) :: map()
  def capture(decision, body, key \\ nil) do
    scope = BillingPolicy.scope(key)
    agreement = BillingPolicy.agreement(scope) |> BillingPolicy.capture(decision.candidates)

    decision =
      if agreement,
        do: %{decision | feature_values: Map.put(decision.feature_values, :billing, agreement)},
        else: decision

    documents =
      Map.new(decision.candidates, fn t ->
        value =
          case fetch(t, DateTime.utc_now(), scope) do
            {:ok, tariff} -> tariff
            _ -> nil
          end

        {key(t), value}
      end)

    if decision.reason == :system_one || decision.feature_values[:quote] ||
         Enum.any?(documents, fn {_, doc} -> not is_nil(doc) end) do
      basis = %{"tariffs" => documents, "terms" => terms(body)}
      %{decision | feature_values: Map.put(decision.feature_values, :economics, basis)}
    else
      decision
    end
  end
end
