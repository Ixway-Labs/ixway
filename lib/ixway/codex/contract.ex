defmodule Ixway.Codex.Contract do
  @moduledoc "Bounded Codex import and quota normalization. JWT claims identify an import, never prove entitlement."
  alias Ixway.Gateway.Subscription

  @doc "Checks ownership confirmation and separates account attributes from the imported tokens."
  @spec import(map()) :: {:ok, map(), map()} | {:error, atom()}
  def import(attrs) do
    with true <- attrs["ownership_confirmed"] in [true, "true"],
         {:ok, document} <- document(attrs["credentials"]),
         tokens when is_map(tokens) <- document["tokens"] || document,
         access when is_binary(access) and byte_size(access) in 20..16_384 <-
           tokens["access_token"],
         refresh when is_binary(refresh) and byte_size(refresh) in 10..16_384 <-
           tokens["refresh_token"],
         {:ok, claims} <- claims(access),
         account when is_binary(account) and byte_size(account) in 1..256 <-
           get_in(claims, ["https://api.openai.com/auth", "chatgpt_account_id"]),
         true <- is_nil(tokens["account_id"]) or tokens["account_id"] == account,
         expires when is_integer(expires) <- claims["exp"],
         {:ok, policy} <- policy(attrs["policy"]),
         label when is_binary(label) and byte_size(label) in 1..128 <- attrs["label"] do
      {:ok,
       %{label: label, provider_account_id: account, token_expires_at: expires, policy: policy},
       %{"access_token" => access, "refresh_token" => refresh}}
    else
      _ -> {:error, :invalid_codex_import}
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, BadMapError] -> {:error, :invalid_codex_import}
  end

  @typedoc """
  What an operator can be told about a login file before importing it. Every
  field is derived from the file itself; none of it is a secret, and the
  tokens are deliberately absent so a summary can be rendered.
  """
  @type summary :: %{
          provider_account_id: String.t(),
          plan_type: String.t(),
          chatgpt_user_id: String.t() | nil,
          token_expires_at: integer(),
          expired?: boolean(),
          auth_mode: String.t() | nil
        }

  @doc """
  Reads a Codex login document and reports what it says, or names the one
  thing wrong with it.

  `import/1` answers a single `:invalid_codex_import` for a dozen different
  faults, which is the right shape for a persistence guard and useless to an
  operator holding the wrong file. This is the same parse with the reason
  kept, so a surface can say "this file has no refresh token" rather than
  "refused". It proves nothing about entitlement — only what the file claims.
  """
  @spec summarize(term()) :: {:ok, summary()} | {:error, atom()}
  def summarize(credentials) do
    with {:ok, document} <- summarize_document(credentials),
         {:ok, tokens} <- summarize_tokens(document),
         {:ok, access} <- summarize_access(tokens),
         :ok <- summarize_refresh(tokens),
         {:ok, claims} <- summarize_claims(access),
         auth = Map.get(claims, "https://api.openai.com/auth", %{}),
         {:ok, account} <- summarize_account(auth, tokens),
         {:ok, expires} <- summarize_expiry(claims) do
      {:ok,
       %{
         provider_account_id: account,
         plan_type: safe_plan(auth["chatgpt_plan_type"]),
         chatgpt_user_id: bounded(auth["chatgpt_user_id"]),
         token_expires_at: expires,
         expired?: expires <= System.system_time(:second),
         auth_mode: bounded(document["auth_mode"])
       }}
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, BadMapError] -> {:error, :unreadable_document}
  end

  defp summarize_document(credentials) do
    case document(credentials) do
      {:ok, document} when is_map(document) -> {:ok, document}
      _ -> {:error, :unreadable_document}
    end
  end

  # Codex writes its tokens under "tokens"; a hand-assembled file may put them
  # at the top level, which `import/1` also accepts.
  defp summarize_tokens(document) do
    case document["tokens"] || document do
      tokens when is_map(tokens) -> {:ok, tokens}
      _ -> {:error, :no_tokens}
    end
  end

  defp summarize_access(tokens) do
    case tokens["access_token"] do
      access when is_binary(access) and byte_size(access) in 20..16_384 -> {:ok, access}
      _ -> {:error, :no_access_token}
    end
  end

  # Ixway takes over refreshing the login, so a file without a refresh token
  # would stop dispatching the moment the access token expired.
  defp summarize_refresh(tokens) do
    case tokens["refresh_token"] do
      refresh when is_binary(refresh) and byte_size(refresh) in 10..16_384 -> :ok
      _ -> {:error, :no_refresh_token}
    end
  end

  defp summarize_claims(access) do
    case claims(access) do
      {:ok, claims} -> {:ok, claims}
      {:error, _} -> {:error, :unreadable_access_token}
    end
  end

  defp summarize_account(auth, tokens) do
    case auth["chatgpt_account_id"] do
      account when is_binary(account) and byte_size(account) in 1..256 ->
        if is_nil(tokens["account_id"]) or tokens["account_id"] == account,
          do: {:ok, account},
          else: {:error, :account_id_mismatch}

      _ ->
        {:error, :not_a_chatgpt_login}
    end
  end

  defp summarize_expiry(claims) do
    case claims["exp"] do
      expires when is_integer(expires) -> {:ok, expires}
      _ -> {:error, :no_token_expiry}
    end
  end

  defp bounded(value) when is_binary(value) and byte_size(value) in 1..256, do: value
  defp bounded(_value), do: nil

  @doc "Decodes the token payload for identity matching without authenticating its claims."
  @spec claims(String.t()) :: {:ok, map()} | {:error, atom()}
  def claims(token) do
    with [_, payload, _] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, claims} when is_map(claims) <- Jason.decode(json) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc "Checks the model restrictions and limits that may accompany an account import."
  @spec policy(term()) :: {:ok, map()} | {:error, atom()}
  def policy(value) when is_map(value) do
    models = Map.get(value, "models", [])

    selection =
      Map.get(
        value,
        "model_selection",
        if(Map.has_key?(value, "models"), do: "selected", else: "all")
      )

    keys = value["key_ids"]
    credit_keys = Map.get(value, "purchased_credit_key_ids", [])
    credit_models = Map.get(value, "purchased_credit_models", [])
    reserve = Map.get(value, "foreground_reserve_percent", 20)
    marginal = value["marginal_usd_per_request"]
    scarcity = Map.get(value, "scarcity_usd_per_request", 0)
    monthly = value["subscription_usd_per_month"]

    if valid_model_selection?(selection, models) and valid_keys?(keys) and valid_reserve?(reserve) and
         valid_credit_policy?(credit_keys, credit_models, keys) and
         Subscription.text?(Map.get(value, "pool_id", "default"), 128) and
         valid_costs?(marginal, monthly, scarcity) do
      {:ok,
       %{
         "models" => Enum.uniq(models),
         "model_selection" => selection,
         "key_ids" => Enum.uniq(keys),
         "purchased_credit_key_ids" => Enum.uniq(credit_keys),
         "purchased_credit_models" => Enum.uniq(credit_models),
         "pool_id" => Map.get(value, "pool_id", "default"),
         "foreground_reserve_percent" => reserve,
         "marginal_usd_per_request" => marginal,
         "scarcity_usd_per_request" => scarcity,
         "subscription_usd_per_month" => monthly
       }}
    else
      {:error, :invalid_account_policy}
    end
  end

  def policy(_), do: {:error, :invalid_account_policy}

  defp valid_credit_policy?(credit_keys, credit_models, keys) do
    valid_keys?(credit_keys) and Enum.all?(credit_keys, &(&1 in keys)) and
      is_list(credit_models) and length(credit_models) <= 64 and
      Enum.all?(credit_models, &valid_model?/1)
  end

  defp valid_costs?(marginal, monthly, scarcity),
    do: optional_cost?(marginal) and optional_cost?(monthly) and cost?(scarcity)

  @doc """
  Normalize a successful authenticated usage read for the selected account.

  Import and refresh bind the access token to that account before making the
  usage request. The provider may omit the ID in its usage response. If it
  echoes an account ID, it must match the requested account.
  """
  @spec account_quota(map(), integer(), String.t()) :: {:ok, map()} | {:error, atom()}
  def account_quota(body, now, account_id) when is_map(body) and is_binary(account_id) do
    with true <- body["account_id"] in [nil, account_id],
         {:ok, quota} <- quota(body, now) do
      {:ok,
       Map.merge(quota, %{
         "purchased_credit_state" => credit_state(body["credits"]),
         "purchased_credit_spend_allowed" => credit_spend_allowed?(body["spend_control"])
       })}
    else
      _ -> {:error, :invalid_quota}
    end
  end

  def account_quota(_body, _now, _account_id), do: {:error, :invalid_quota}

  defp credit_spend_allowed?(nil), do: true
  defp credit_spend_allowed?(%{"reached" => false}), do: true
  defp credit_spend_allowed?(_control), do: false

  defp credit_state(%{"has_credits" => true, "unlimited" => false, "balance" => balance})
       when is_binary(balance) and byte_size(balance) in 1..32 do
    case Float.parse(balance) do
      {amount, ""} when amount > 0 -> "available"
      {amount, ""} when amount <= 0 -> "depleted"
      _ -> "unknown"
    end
  end

  defp credit_state(%{"has_credits" => false, "unlimited" => false, "balance" => balance})
       when balance in [nil, "0", "0.0"],
       do: "depleted"

  defp credit_state(_), do: "unknown"

  @doc "Normalizes the provider’s rate windows relative to the supplied observation time."
  @spec quota(map(), integer()) :: {:ok, map()} | {:error, atom()}
  def quota(body, now) when is_map(body) do
    rate = body["rate_limit"]
    extras = Map.get(body, "additional_rate_limits", []) || []

    with true <-
           is_map(rate) and is_list(extras) and length(extras) <= 32 and
             Enum.all?(extras, &is_map/1),
         rates <- [rate | Enum.map(extras, & &1["rate_limit"])],
         true <- Enum.all?(rates, &is_map/1),
         true <- Enum.all?(extras, &valid_bucket?/1),
         windows <-
           quota_windows(rate, "all-models", nil) ++ Enum.flat_map(extras, &extra_windows/1),
         true <- windows != [] and Enum.all?(windows, &valid_window?(&1, now)) do
      # `limit_window_seconds` names the window (5 hours, a week); the slot a
      # window arrives in does not, because plans order them differently.
      normalized =
        Enum.map(
          windows,
          &Map.take(&1, ~w(used_percent reset_at limit_window_seconds bucket models))
        )

      {:ok,
       %{
         "windows" => normalized,
         "allowed" => Enum.all?(rates, &(&1["allowed"] == true and &1["limit_reached"] == false)),
         "main_limit_reached" => rate["allowed"] == false and rate["limit_reached"] == true,
         "additional_limits_allowed" =>
           Enum.all?(tl(rates), &(&1["allowed"] == true and &1["limit_reached"] == false)),
         "plan_type" => safe_plan(body["plan_type"]),
         "source" => "codex_usage"
       }}
    else
      _ -> {:error, :invalid_quota}
    end
  rescue
    _ in [BadMapError, ArgumentError] -> {:error, :invalid_quota}
  end

  def quota(_, _), do: {:error, :invalid_quota}

  defp quota_windows(rate, bucket, models) do
    [rate["primary_window"], rate["secondary_window"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn w ->
      if is_map(w), do: Map.merge(w, %{"bucket" => bucket, "models" => models}), else: w
    end)
  end

  defp valid_bucket?(extra),
    do: Subscription.text?(extra["metered_feature"] || extra["limit_name"], 128)

  defp extra_windows(extra) do
    bucket = extra["metered_feature"] || extra["limit_name"]
    # Unknown opaque feature names must not disclose model-specific capacity.
    # A provider model slug or an exact model-shaped limit name scopes the bucket.
    model = extra["normal_model_slug"] || extra["limit_name"]

    models =
      if Subscription.text?(model, 128), do: [String.downcase(model)], else: []

    quota_windows(extra["rate_limit"], bucket, models)
  end

  defp valid_window?(w, now) when is_map(w) do
    is_number(w["used_percent"]) and w["used_percent"] >= 0 and w["used_percent"] <= 100 and
      is_integer(w["reset_at"]) and w["reset_at"] > now and w["reset_at"] <= now + 32 * 86_400
  end

  defp valid_window?(_, _), do: false

  @doc """
  A plan name this build recognizes, or `"unknown"`.

  Bounded on purpose: the value reaches operator surfaces and quota records,
  and both a provider's new plan name and a malformed claim must land
  somewhere harmless rather than being rendered verbatim.
  """
  @spec safe_plan(term()) :: String.t()
  def safe_plan(value)
      when value in ["free", "plus", "pro", "team", "business", "enterprise", "edu"],
      do: value

  def safe_plan(value) when value in ["prolite", "promax"], do: "pro"
  def safe_plan(_), do: "unknown"

  defp valid_models?(models),
    do: is_list(models) and length(models) in 1..64 and Enum.all?(models, &valid_model?/1)

  defp valid_model_selection?("all", models),
    do: is_list(models) and length(models) <= 256 and Enum.all?(models, &valid_model?/1)

  defp valid_model_selection?("selected", models), do: valid_models?(models)
  defp valid_model_selection?(_, _), do: false

  defp valid_model?(model),
    do: is_binary(model) and byte_size(model) in 1..128 and not String.contains?(model, "*")

  # An empty allowlist is valid: the account is connected and no key can use
  # it until one is added, which is the same state a revoked key leaves.
  defp valid_keys?(keys),
    do:
      is_list(keys) and length(keys) in 0..256 and
        Enum.all?(keys, &match?({:ok, _}, Ecto.UUID.cast(&1)))

  defp valid_reserve?(value), do: is_number(value) and value >= 0 and value < 100
  defp cost?(v), do: is_number(v) and v >= 0 and v <= 100_000
  defp optional_cost?(nil), do: true
  defp optional_cost?(v), do: cost?(v)
  defp document(v) when is_map(v), do: {:ok, v}
  defp document(v) when is_binary(v) and byte_size(v) <= 65_536, do: Jason.decode(v)
  defp document(_), do: :error
end
