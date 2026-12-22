defmodule Ixway.Economics.Quotes do
  @moduledoc """
  Pure request-scoped economics over the live route projection. Signed claims
  constrain each dispatch; they reserve neither money nor capacity. A ticket
  may be used for identical requests until expiry, each a separately billed call.
  """
  alias Ixway.Economics.{Tariff, Tariffs}
  alias Ixway.Gateway.BillingPolicy
  alias Ixway.Gateway.{Registry, RoutingPolicy}
  alias Ixway.Routing.Intelligence.Config

  @doc "Builds short-lived quote claims and route economics for one fixed target or a bounded pool."
  @spec issue(key :: map(), body :: map(), headers :: list(), decision :: map(), options :: map()) ::
          {:ok, map(), map()} | {:error, atom()}
  def issue(key, body, headers, decision, options) do
    scope = options["scope"] || "fixed_target"

    targets =
      if scope == "fixed_target", do: Enum.take(decision.candidates, 1), else: decision.candidates

    if scope in ~w(fixed_target bounded_targets) and length(targets) in 1..16 do
      version = route_version(key)
      economics = economics(targets, body, key)

      expires =
        Enum.reduce(economics["routes"], DateTime.add(DateTime.utc_now(:second), 30), &expiry/2)

      claims = %{
        "key_id" => key.id,
        "billing_scope" => BillingPolicy.scope(key),
        "request" => request_hash(body, headers),
        "route_version" => version,
        "pricing_version" => Tariff.version(),
        "economics_revision" =>
          Config.fingerprint(%{
            "tariffs" => Map.new(economics["routes"], &{Tariffs.key(&1), &1["tariff"]}),
            "terms" => economics["terms"]
          }),
        "policy_id" => to_string(decision.policy_id),
        "targets" => Enum.map(targets, &string_target/1),
        "scope" => scope,
        "quote_id" => Ecto.UUID.generate(),
        "expires_at" => DateTime.to_iso8601(expires),
        "cost" => economics["cost"],
        "terms" => economics["terms"]
      }

      result =
        Map.merge(
          economics,
          Map.take(claims, ~w(quote_id route_version pricing_version scope expires_at))
        )

      if version == route_version(key),
        do: {:ok, claims, Map.put(result, "schema_version", "1")},
        else: {:error, :quote_scope_changed}
    else
      {:error, :quote_scope_changed}
    end
  end

  @doc "Rechecks the request, policy, route revisions and expiry before narrowing the decision to quoted targets."
  @spec validate(
          claims :: map(),
          key :: map(),
          body :: map(),
          headers :: list(),
          decision :: map()
        ) :: {:ok, map()} | {:error, atom()}
  def validate(claims, key, body, headers, decision) do
    allowed = Enum.map(decision.candidates, &string_target/1)

    with true <- claims["key_id"] == key.id and claims["request"] == request_hash(body, headers),
         true <- claims["route_version"] == route_version(key),
         true <- claims["pricing_version"] == Tariff.version(),
         true <- claims["policy_id"] == to_string(decision.policy_id),
         {:ok, expiry, _} <- DateTime.from_iso8601(claims["expires_at"]),
         true <- DateTime.compare(DateTime.utc_now(), expiry) == :lt,
         targets when is_list(targets) and length(targets) in 1..16 <- claims["targets"],
         true <- Enum.all?(targets, &(&1 in allowed)) do
      candidates = Enum.map(targets, &%{backend: &1["backend"], model: &1["model"]})

      feature_values =
        Map.put(
          decision.feature_values,
          :quote,
          Map.take(
            claims,
            ~w(quote_id scope route_version pricing_version economics_revision expires_at cost)
          )
        )

      {:ok,
       %{
         decision
         | candidates: candidates,
           selected: hd(candidates),
           feature_values: feature_values
       }}
    else
      _ -> {:error, :quote_scope_changed}
    end
  end

  @doc "Checks whether a captured quote still matches the decision economics, routing configuration and time."
  @spec current?(decision :: map(), key :: map()) :: boolean()
  def current?(decision, key) do
    case decision.feature_values[:quote] do
      nil ->
        true

      q ->
        with true <- q["route_version"] == route_version(key),
             true <- q["pricing_version"] == Tariff.version(),
             true <-
               q["economics_revision"] == Config.fingerprint(decision.feature_values[:economics]),
             {:ok, expiry, _} <- DateTime.from_iso8601(q["expires_at"]),
             do: DateTime.compare(DateTime.utc_now(), expiry) == :lt,
             else: (_ -> false)
    end
  end

  @doc "Fingerprints a request body with the headers that determine its quote scope."
  @spec request_hash(body :: map(), headers :: list()) :: String.t()
  def request_hash(body, headers), do: Config.fingerprint({body, scope_headers(headers)})

  @doc "Sorts the routing, dialect and session headers bound to a quote, excluding credentials and receipt tokens."
  @spec scope_headers(headers :: list()) :: list()
  def scope_headers(headers) do
    Enum.filter(headers, fn {k, _} ->
      (String.starts_with?(k, "x-ixway-") and
         k not in ~w(x-ixway-key x-ixway-quote x-ixway-receipt-token x-ixway-max-cost-usd)) or
        k in ~w(anthropic-beta anthropic-version x-session-id x-claude-code-session-id session-id thread-id)
    end)
    |> Enum.sort()
  end

  @doc "Fingerprints the key policy, routes, pricing and agreement used to evaluate quote freshness."
  @spec route_version(key :: map()) :: String.t()
  def route_version(key) do
    Config.fingerprint(
      {Tariff.version(), Registry.config(), RoutingPolicy.default_for(key),
       Map.take(key, [
         :id,
         :project_id,
         :status,
         :allowed_intents,
         :default_intent,
         :intent_mapping_patterns
       ]), Tariffs.all(BillingPolicy.scope(key)),
       BillingPolicy.agreement(BillingPolicy.scope(key)), Config.profiles()}
    )
  end

  @doc "Returns the route estimates, common terms and aggregate cost classification for the proposed request."
  @spec economics(list(), map(), map() | nil) :: map()
  def economics(targets, body, key \\ nil) do
    terms = Tariffs.terms(body)
    input = div(byte_size(Jason.encode!(body)), 4)
    output = output_cap(body)

    routes = Enum.map(targets, &route_economics(&1, body, input, output, terms, key))
    %{"routes" => routes, "terms" => terms, "cost" => aggregate(routes)}
  end

  defp route_economics(target, body, input, output, terms, key) do
    case Tariffs.fetch(target, DateTime.utc_now(), BillingPolicy.scope(key)) do
      {:ok, tariff} ->
        output =
          output ||
            if(Map.has_key?(body, "questions"),
              do: get_in(tariff, ["bounds", "output_tokens"])
            )

        estimate =
          if output,
            do: Tariff.estimate(tariff, input, output, terms),
            else: %{cost_usd: nil, breakdown: %{"reason" => "output_limit_unknown"}}

        bound =
          if bound_request?(body),
            do: Tariff.upper_bound(tariff, output, terms),
            else: {:error, :unsupported_request}

        Map.merge(string_target(target), %{
          "tariff" => tariff,
          "estimate_usd" => decimal(estimate.cost_usd),
          "upper_bound_usd" => bound_value(bound),
          "reason" => estimate.breakdown["reason"]
        })

      {:error, reason} ->
        Map.merge(string_target(target), %{
          "tariff" => nil,
          "estimate_usd" => nil,
          "upper_bound_usd" => nil,
          "reason" => to_string(reason)
        })
    end
  end

  defp aggregate(routes) do
    complete_bounds = Enum.all?(routes, &is_binary(&1["upper_bound_usd"]))
    complete_estimates = Enum.all?(routes, &is_binary(&1["estimate_usd"]))

    kind =
      cond do
        complete_bounds -> "upper_bound"
        complete_estimates -> "estimate"
        true -> "unknown"
      end

    amount_key = if complete_bounds, do: "upper_bound_usd", else: "estimate_usd"

    total =
      if complete_bounds or complete_estimates,
        do: Enum.reduce(routes, Decimal.new(0), &Decimal.add(&2, Decimal.new(&1[amount_key])))

    %{
      "kind" => kind,
      "amount" => decimal(total),
      "currency" => "USD",
      "coverage" => "all_permitted_attempts",
      "basis" =>
        if(complete_bounds, do: "declared_provider_limits", else: "bytes_divided_by_four"),
      "reservation" => false
    }
  end

  @doc "Returns the largest supplied output limit when every supplied limit is a positive integer."
  @spec output_cap(body :: map()) :: pos_integer() | nil
  def output_cap(body) do
    caps =
      for field <- ~w(max_tokens max_output_tokens max_completion_tokens),
          body[field] != nil,
          do: body[field]

    if caps != [] and Enum.all?(caps, &(is_integer(&1) and &1 > 0)), do: Enum.max(caps)
  end

  @doc "Checks an optional decimal cost ceiling against the quoted upper bound, accepting equality."
  @spec cap(claims :: map() | nil, amount :: term()) :: :ok | {:error, atom()}
  def cap(_, nil), do: :ok

  def cap(%{"cost" => %{"kind" => "upper_bound", "amount" => bound}}, amount)
      when is_binary(amount) and byte_size(amount) <= 32 do
    case Decimal.parse(amount) do
      {%Decimal{coef: coef, exp: exp} = value, ""} when is_integer(coef) and exp in -18..18 ->
        if Decimal.compare(value, 0) != :lt and Decimal.compare(Decimal.new(bound), value) != :gt,
          do: :ok,
          else: {:error, :cost_cap_exceeded}

      _ ->
        {:error, :cost_cap_exceeded}
    end
  end

  def cap(_, _), do: {:error, :bound_unavailable}

  defp expiry(route, expiry) do
    case get_in(route, ["tariff", "effective_to"]) do
      nil ->
        expiry

      value ->
        {:ok, finish, _} = DateTime.from_iso8601(value)
        Enum.min([expiry, finish], DateTime)
    end
  end

  defp bound_request?(body),
    do:
      Tariffs.request_coverage?(body) and body["service_tier"] in [nil, "standard"] and
        body["n"] in [nil, 1] and body["best_of"] in [nil, 1]

  defp bound_value({:ok, value}), do: decimal(value)
  defp bound_value(_), do: nil
  defp decimal(nil), do: nil
  defp decimal(d), do: Decimal.to_string(d, :normal)

  defp string_target(t),
    do: %{"backend" => t[:backend] || t["backend"], "model" => t[:model] || t["model"]}
end
