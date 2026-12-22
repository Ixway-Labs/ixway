defmodule Ixway.Routing.Intelligence.Config do
  @moduledoc "Validated, credential-reference-only System One profiles (ADR-0122)."
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Security.CredentialEnv

  @setting "routing.system_one.profiles"

  # No judge vendor is assumed. A judge that names no provider is an
  # unconfigured compatible endpoint, which validation refuses until the
  # operator gives it an origin. Naming a hosted provider fills that
  # provider's own connection fields (`@provider_defaults`).
  @defaults %{
    "enabled" => true,
    "api_enabled" => false,
    "return_meta" => false,
    "resource_key" => nil,
    "api_key_ids" => [],
    "provider" => "endpoint",
    "model" => "",
    "base_url" => "",
    "residency" => "cloud",
    "credential" => nil,
    "timeout_ms" => 5_000,
    "max_request_bytes" => 65_536,
    "max_age_ms" => 900_000,
    "threshold" => 0.9,
    "answer_threshold" => 0.9,
    "cards" => [],
    "rates" => %{},
    "epoch" => "1",
    "sample_rate" => 1.0,
    "max_queue_age_ms" => 60_000,
    "max_concurrent" => 2,
    "calls_per_minute" => 120,
    "failure_limit" => 3,
    "reservation_usd" => "0.01",
    "daily_budget_usd" => "1.00"
  }

  @provider_defaults %{
    "typesafe" => %{
      "model" => "jev-1.13.0",
      "base_url" => "https://api.typesafe.ai",
      "residency" => "cloud",
      "credential" => %{"env" => "JEV_API_KEY"}
    }
  }

  @doc "Names the operator setting that stores the evaluation profiles."
  @spec setting() :: String.t()
  def setting, do: @setting

  @doc "An unconfigured judge: every limit at its default and no endpoint."
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc "Fill what `profile` leaves out: the named provider's connection fields, then the defaults."
  @spec with_defaults(profile :: map()) :: map()
  def with_defaults(profile) when is_map(profile) do
    @defaults
    |> Map.merge(Map.get(@provider_defaults, profile["provider"], %{}))
    |> Map.merge(profile)
  end

  @doc "Reads the local settings snapshot for all profiles."
  @spec profiles() :: map()
  def profiles, do: Settings.value!(@setting)

  @doc "Looks up and validates a named profile from the local snapshot."
  @spec fetch(name :: String.t()) :: {:ok, map()} | {:error, :profile_unavailable}
  def fetch(name) do
    case Map.fetch(profiles(), name) do
      {:ok, value} -> profile(value)
      :error -> {:error, :profile_unavailable}
    end
  end

  @doc "Authoritative off-path profile read under the same transaction lock as setting edits."
  @spec fetch_current(name :: String.t()) :: {:ok, map()} | {:error, :profile_unavailable}
  def fetch_current(name) do
    Repo.query!("SELECT pg_advisory_xact_lock(29092026, hashtext($1))", [@setting])

    with profiles <- Settings.current_values([@setting])[@setting],
         {:ok, value} <- Map.fetch(profiles, name),
         {:ok, profile} <- profile(value),
         do: {:ok, profile},
         else: (_ -> {:error, :profile_unavailable})
  end

  @doc "Checks profile names, count and declarations and returns the normalized profiles."
  @spec validate(value :: term()) :: {:ok, map()} | {:error, String.t()}
  def validate(value) when is_map(value) and map_size(value) <= 32 do
    Enum.reduce_while(value, {:ok, %{}}, fn {name, profile}, {:ok, acc} ->
      with true <- is_binary(name) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, name),
           {:ok, normalized} <- profile(profile) do
        {:cont, {:ok, Map.put(acc, name, normalized)}}
      else
        _ -> {:halt, {:error, "Invalid System One profile: #{safe_name(name)}"}}
      end
    end)
  end

  def validate(_value),
    do: {:error, "System One profiles must be an object with at most 32 entries"}

  @doc "Applies defaults and checks a profile’s identity, access, limits, cards and rates."
  @spec profile(value :: term()) :: {:ok, map()} | {:error, :invalid_profile}
  def profile(value) when is_map(value) do
    p = with_defaults(value)

    valid =
      Map.keys(value) -- Map.keys(@defaults) == [] and
        api_access?(p) and identity?(p) and limits?(p) and cards?(p["cards"]) and
        rates?(p["rates"])

    if valid, do: {:ok, p}, else: {:error, :invalid_profile}
  end

  def profile(_value), do: {:error, :invalid_profile}

  defp api_access?(p) do
    is_boolean(p["api_enabled"]) and is_list(p["api_key_ids"]) and length(p["api_key_ids"]) <= 256 and
      Enum.all?(p["api_key_ids"], &match?({:ok, _}, Ecto.UUID.cast(&1)))
  end

  @doc "Field-specific validation messages, without interpolating submitted values or credentials."
  @spec validation_errors(value :: map()) :: map()
  def validation_errors(value) do
    p = with_defaults(value)

    checks = [
      {"profile", Map.keys(value) -- Map.keys(@defaults) == [], "Unsupported judge settings."},
      {"return_meta", metadata_options?(p),
       "Runtime metadata is optional for Endpoint judges; a resource binding requires Local location."},
      {"enabled", is_boolean(p["enabled"]), "Choose whether evaluations are enabled."},
      {"api_key_ids", api_access?(p), "Select at most 256 valid client keys."},
      {"provider", p["provider"] in ~w(typesafe endpoint cloudflare),
       "Choose a supported provider."},
      {"model", text?(p["model"], 160) and not moving_alias?(p["model"]),
       "Enter a model version (up to 160 bytes); latest and preview aliases are not supported."},
      {"residency", p["residency"] in ~w(local cloud), "Choose Cloud or Declared local."},
      {"base_url", endpoint?(p), endpoint_error(p)},
      {"credential_name", credential?(p["credential"]) and authenticated?(p),
       "Enter an environment variable name (uppercase letters, digits and underscores), a stored secret name, or a new API key. This provider requires a credential."},
      {"threshold", probability?(p["threshold"]),
       "Candidate adequacy threshold must be greater than 0.5 and at most 1."},
      {"answer_threshold", probability?(p["answer_threshold"]),
       "Answer escalation threshold must be greater than 0.5 and at most 1."},
      {"epoch", text?(p["epoch"], 128), "Enter a policy epoch (up to 128 bytes)."},
      {"sample_rate", bounded?(p["sample_rate"], 0, 1), "Sampling rate must be between 0 and 1."},
      {"reservation_usd", positive_reservation?(p["reservation_usd"]),
       "Reservation per call must be a positive USD amount."},
      {"daily_budget_usd", rate?(p["daily_budget_usd"]),
       "Daily judge budget must be a nonnegative USD amount."},
      {"cards_json", cards?(p["cards"]),
       "Capability cards must be an array of at most 32 unique backend/model pairs with nonempty descriptions (up to 2,000 bytes)."},
      {"input_rate", rates?(p["rates"]),
       "Declare both nonnegative token rates and a rate source, or leave both rates empty."}
    ]

    integer_checks =
      for {field, label, low, high} <- [
            {"timeout_ms", "Evaluation timeout (ms)", 100, 30_000},
            {"max_request_bytes", "Maximum evaluation bytes", 1_024, 131_072},
            {"max_age_ms", "Task evidence freshness (ms)", 1_000, 86_400_000},
            {"max_queue_age_ms", "Maximum queued age (ms)", 1_000, 3_600_000},
            {"max_concurrent", "Concurrent calls", 1, 32},
            {"calls_per_minute", "Calls per minute", 1, 10_000},
            {"failure_limit", "Errors before suppression", 1, 100}
          ],
          do:
            {field, integer?(p[field], low, high),
             "#{label} must be a whole number between #{low} and #{high}."}

    Map.new(for {field, false, message} <- checks ++ integer_checks, do: {field, message})
  end

  defp endpoint_error(%{"provider" => "cloudflare"}),
    do:
      "Cloudflare requires model clef or clef-flash, Cloud location, and an account endpoint ending in /accounts/<32-character Account ID>/ai."

  defp endpoint_error(%{"provider" => "typesafe"}),
    do: "TypeSafe requires https://api.typesafe.ai and Cloud location."

  defp endpoint_error(_),
    do: "Enter an HTTP(S) endpoint origin, without a path, credentials, query or fragment."

  defp authenticated?(%{"provider" => "typesafe", "credential" => nil}), do: false
  defp authenticated?(%{"provider" => "cloudflare", "credential" => nil}), do: false
  defp authenticated?(_), do: true

  # Keep the serving read free of form-message construction. Detailed errors
  # are requested only on the operator's invalid save path.
  defp identity?(p) do
    metadata_options?(p) and is_boolean(p["enabled"]) and
      p["provider"] in ["typesafe", "endpoint", "cloudflare"] and
      text?(p["model"], 160) and not moving_alias?(p["model"]) and
      p["residency"] in ["local", "cloud"] and endpoint?(p) and credential?(p["credential"]) and
      authenticated?(p)
  end

  defp metadata_options?(p) do
    is_boolean(p["return_meta"]) and
      (p["return_meta"] == false or p["provider"] == "endpoint") and
      (is_nil(p["resource_key"]) or (p["residency"] == "local" and text?(p["resource_key"], 255)))
  end

  defp limits?(p) do
    integer?(p["timeout_ms"], 100, 30_000) and integer?(p["max_request_bytes"], 1_024, 131_072) and
      integer?(p["max_age_ms"], 1_000, 86_400_000) and probability?(p["threshold"]) and
      probability?(p["answer_threshold"]) and text?(p["epoch"], 128) and admission_limits?(p)
  end

  defp admission_limits?(p) do
    Enum.all?([
      bounded?(p["sample_rate"], 0, 1),
      integer?(p["max_queue_age_ms"], 1_000, 3_600_000),
      integer?(p["max_concurrent"], 1, 32),
      integer?(p["calls_per_minute"], 1, 10_000),
      integer?(p["failure_limit"], 1, 100),
      positive_reservation?(p["reservation_usd"]),
      rate?(p["daily_budget_usd"])
    ])
  end

  defp bounded?(value, low, high), do: is_number(value) and value >= low and value <= high

  @doc "Produces a deterministic digest for comparing evaluation inputs across processes."
  @spec fingerprint(value :: term()) :: String.t()
  def fingerprint(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  @doc "Encodes a backend and model as one unambiguous card key."
  @spec target_id(target :: map()) :: String.t()
  def target_id(target),
    do: Jason.encode!([target[:backend] || target["backend"], target[:model] || target["model"]])

  @doc "Whether `cards` is a valid capability-card list, independent of any judge's endpoint."
  @spec valid_cards?(cards :: term()) :: boolean()
  def valid_cards?(cards), do: cards?(cards)

  @doc "Indexes the declared model descriptions by target key."
  @spec cards(profile :: map()) :: map()
  def cards(profile), do: Map.new(profile["cards"], &{target_id(&1), &1["description"]})

  @doc "Requires a local evaluation profile for work restricted to local processing."
  @spec allowed?(profile :: map(), residency :: atom() | String.t() | nil) :: boolean()
  def allowed?(%{"residency" => "local"}, _residency), do: true
  def allowed?(_profile, residency), do: residency not in [:local_only, "local_only"]

  defp moving_alias?(model), do: String.ends_with?(model, ["-latest", "-preview", ":latest"])
  defp safe_name(name) when is_binary(name), do: String.slice(name, 0, 64)
  defp safe_name(_), do: "invalid name"

  defp text?(value, max),
    do:
      is_binary(value) and String.valid?(value) and String.trim(value) != "" and
        byte_size(value) <= max

  defp integer?(value, min, max), do: is_integer(value) and value >= min and value <= max
  defp probability?(value), do: is_number(value) and value > 0.5 and value <= 1

  defp endpoint?(%{
         "provider" => "typesafe",
         "base_url" => "https://api.typesafe.ai",
         "residency" => "cloud"
       }),
       do: true

  defp endpoint?(%{"provider" => "endpoint", "base_url" => url}) when is_binary(url) do
    uri = URI.parse(url)

    uri.scheme in ["https", "http"] and is_binary(uri.host) and uri.host != "" and
      is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) and
      uri.path in [nil, "", "/"] and byte_size(url) <= 512
  end

  # Workers AI's account endpoint is cloud-only. The short model selector is
  # also the returned identity; neither hosted selector promises pinned weights.
  defp endpoint?(%{
         "provider" => "cloudflare",
         "base_url" => url,
         "model" => model,
         "residency" => "cloud"
       })
       when is_binary(url) do
    model in ~w(clef clef-flash) and
      Regex.match?(
        ~r/\Ahttps:\/\/api\.cloudflare\.com\/client\/v4\/accounts\/[a-fA-F0-9]{32}\/ai\z/,
        url
      )
  end

  defp endpoint?(_), do: false

  defp credential?(nil), do: true

  defp credential?(%{"env" => name} = c),
    do:
      map_size(c) == 1 and is_binary(name) and Regex.match?(~r/\A[A-Z][A-Z0-9_]{0,127}\z/, name) and
        CredentialEnv.allowed?(name)

  defp credential?(%{"secret" => name} = c), do: map_size(c) == 1 and text?(name, 128)
  defp credential?(_), do: false

  defp cards?(cards) when is_list(cards) and length(cards) <= 32 do
    Enum.all?(cards, fn
      %{"backend" => backend, "model" => model, "description" => description} = c ->
        Map.keys(c) -- ~w(backend model description evidence_ref revision) == [] and
          optional_text?(c["evidence_ref"], 512) and optional_text?(c["revision"], 128) and
          text?(backend, 128) and text?(model, 160) and
          text?(description, 2_000)

      _ ->
        false
    end) and length(Enum.uniq_by(cards, &target_id/1)) == length(cards)
  end

  defp cards?(_), do: false
  defp optional_text?(nil, _), do: true
  defp optional_text?(value, max), do: text?(value, max)

  defp rates?(rates) when is_map(rates) and map_size(rates) == 0, do: true

  defp rates?(%{"input" => input, "output" => output, "source" => source} = rates),
    do: map_size(rates) == 3 and rate?(input) and rate?(output) and text?(source, 256)

  defp rates?(_), do: false

  defp positive_reservation?(value),
    do: rate?(value) and Decimal.compare(Decimal.new(value), 0) == :gt

  defp rate?(value) when is_binary(value) and byte_size(value) <= 32 do
    case Decimal.parse(value) do
      {rate, ""} ->
        not Decimal.nan?(rate) and not Decimal.inf?(rate) and Decimal.compare(rate, 0) != :lt

      _ ->
        false
    end
  end

  defp rate?(_), do: false
end
