defmodule Ixway.Security.CredentialEnv do
  @moduledoc """
  Which process environment variables an operator-configured credential
  reference may name.

  A provider `credential_env`, a tariff feed `token_env`, a webhook
  `secret_env` and a judge `credential.env` each turn a *name* chosen in the
  UI, an API call or an MCP plan into the *value* of that variable, then send
  it to a destination chosen in the same place. The variables Ixway itself
  boots from (`SECRET_KEY_BASE`, `DATABASE_URL`, the encryption keyring, the
  admin and metrics tokens, the OIDC client secret, ...) must never be
  reachable that way: a reference to one is a request to hand the
  installation's own secret to a host the writer picked.

  The rule is a deny-list, not an allow-list, so a provider with
  `credential_env=OPENAI_API_KEY`, a feed with `IXWAY_TARIFF_FEED_TOKEN` and a
  webhook with `IXWAY_FINOPS_WEBHOOK_SECRET` keep working. It is enforced
  where a reference is accepted (write and validation time, with a clear
  error) and where one is resolved off the request path, so a reference stored
  before the rule existed cannot resolve either. It is a pure function of the
  name, with no I/O and no dependency on the rest of Ixway.

  Every `IXWAY_*` name `priv/runtime.exs` reads is covered by the prefixes
  below; a test scans that file so a new runtime variable cannot silently be
  left reachable. Variables read only through a Configure setting's `env:`
  binding are not scanned: the ones that carry a secret are listed in
  `@reserved_prefixes` by hand.
  """

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,127}\z/

  # Individually reserved bootstrap and deployment variables.
  @reserved_exact MapSet.new(~w(
    SECRET_KEY_BASE DATABASE_URL QUERY_DATABASE_URL PGPASSWORD POSTGRES_PASSWORD IXWAY_COMPOSE_DB_PASSWORD
    MAILER_API_KEY IXWAY_API_KEY IXWAY_CLOUD_ORIGIN IXWAY_EXPERIMENT_ROADRUNNER
  ))

  # Everything the release and runtime configuration read as Ixway's own.
  @reserved_prefixes ~w(
    RELEASE_ MAILER_
    IXWAY_ADMIN IXWAY_ENCRYPTION IXWAY_OIDC_ IXWAY_METRICS_ IXWAY_MANAGE IXWAY_BILLING_
    IXWAY_EXTRACT IXWAY_CLASSIFICATION IXWAY_TELEMETRY_ IXWAY_TRACE_EXPORT_ IXWAY_ANALYTICS_
    IXWAY_OTLP_ IXWAY_INSTALLATION_ IXWAY_AUTH IXWAY_DATABASE_ IXWAY_MCP_ IXWAY_INTEL_
    IXWAY_CLAUDE_SUBSCRIPTION_
    IXWAY_CODEX_ IXWAY_EGRESS_ IXWAY_QUERY IXWAY_ASK IXWAY_OPERATIONAL_ IXWAY_FEEDBACK_
  )

  @doc "Whether this variable name is shaped like one and is not an Ixway-owned variable."
  @spec allowed?(name :: term()) :: boolean()
  def allowed?(name), do: validate(name) == :ok

  @doc """
  `:ok`, or why the name cannot be a credential reference: `:invalid` for a
  malformed name, `:reserved` for one Ixway owns.
  """
  @spec validate(name :: term()) :: :ok | {:error, :invalid | :reserved}
  def validate(name) when is_binary(name) do
    cond do
      not Regex.match?(@name, name) -> {:error, :invalid}
      reserved?(name) -> {:error, :reserved}
      true -> :ok
    end
  end

  def validate(_name), do: {:error, :invalid}

  @doc "Whether Ixway owns this variable. Case-insensitive: some platforms fold names."
  @spec reserved?(name :: String.t()) :: boolean()
  def reserved?(name) when is_binary(name) do
    upper = String.upcase(name)

    MapSet.member?(@reserved_exact, upper) or
      Enum.any?(@reserved_prefixes, &String.starts_with?(upper, &1))
  end

  @doc """
  The non-empty value of an allowed variable, or `:error` for a reserved,
  malformed, unset or empty one. The only way an outbound credential should be
  read from the environment.
  """
  @spec fetch(name :: term()) :: {:ok, String.t()} | :error
  def fetch(name) do
    # Reserved-ness only: a stored reference with an unusual but harmless
    # name resolves exactly as it did before the deny-list existed.
    with true <- is_binary(name) and name != "" and not String.contains?(name, ["=", <<0>>]),
         false <- reserved?(name),
         value when is_binary(value) and value != "" <- System.get_env(name) do
      {:ok, value}
    else
      _ -> :error
    end
  end

  @doc "A sentence for a refused name, safe to show: it names the variable, never a value."
  @spec message(name :: String.t(), :invalid | :reserved) :: String.t()
  def message(_name, :invalid),
    do: "Name an environment variable with letters, digits and underscores."

  def message(name, :reserved),
    do:
      "#{name} is one of Ixway's own settings and cannot be used as a credential. " <>
        "Use a variable of your own, or a stored secret."
end
