defmodule Ixway.Operator.SystemOneProfiles do
  @moduledoc """
  Atomic operator setup for typed judges, with credential references and audited settings.

  Provider changes reset connection-specific fields while retaining policy and
  accounting edits. The Cloudflare form derives its endpoint from the account
  ID; stored profiles retain the existing endpoint contract, and edit forms
  recover the account ID from it. Drafts never return credential plaintext.
  Save validation returns field messages, while persistence errors retain their
  safe explanation. Neither path evaluates a judge.

  `put_checked/5` is the checked edit: Gateway › Routing › Judges and
  a `judge.put` plan (`Ixway.Admin.Operations.JudgePut`) both call it. It
  re-checks the caller's authority with assurance and refuses a judge that
  changed since it was reviewed, under the same lock as the write.
  `delete_checked/3` uses the same authority and revision checks, refuses
  current consumers, and retains credentials and historical evidence.
  """
  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Operator.{Connections, ModelCard, Secret, Secrets, Setting, Settings}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.Config

  @doc "Persists the judge profile and credential references under the supplied actor."
  @spec save(map(), binary() | nil) :: {:ok, map()} | {:error, term()}
  def save(params, actor_id), do: save(params, actor_id, [])

  defp save(params, actor_id, opts) do
    with {:ok, name, profile, secret} <- proposal(params) do
      persist(params, actor_id, name, profile, secret, opts) |> publish()
    end
  end

  @doc """
  Saves the judge `params` describe as `scope`: replaces the judge stored as
  `original`, or adds one when `original` is nil.

  `expected` is the stored judge's `revision/1` as it was reviewed (nil for a
  new one); a judge that changed since is refused as `:stale_revision`. The
  caller's authority for `routing.system_one.profiles` is re-checked with
  assurance. `params` may not carry a new credential value here: a key is
  stored in the vault first, through its own step, and named by reference.
  """
  @spec put_checked(
          scope :: Ixway.Accounts.Scope.t() | nil,
          original :: String.t() | nil,
          params :: map(),
          expected :: String.t() | nil,
          source :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def put_checked(scope, original, params, expected, source \\ "system_one_setup") do
    action = Settings.effective_authority(scope, Settings.authority(Config.setting()))

    Access.with_authority(scope, action, nil, fn ->
      params
      |> Map.delete("credential_value")
      |> save(scope.user && scope.user.id,
        source: source,
        expected: {blank(original), expected}
      )
    end)
  end

  @doc "Deletes an unreferenced judge at its reviewed revision; keeps credentials and evidence."
  @spec delete_checked(
          scope :: Ixway.Accounts.Scope.t() | nil,
          name :: String.t(),
          expected :: String.t()
        ) :: {:ok, map()} | {:error, term()}
  def delete_checked(scope, name, expected) when is_binary(name) and is_binary(expected) do
    action = Settings.effective_authority(scope, Settings.authority(Config.setting()))

    Access.with_authority(scope, action, nil, fn ->
      delete_saved(name, expected, scope.user && scope.user.id) |> publish()
    end)
  end

  def delete_checked(_scope, _name, _expected), do: {:error, :stale_revision}

  defp delete_saved(name, expected, actor_id) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(81473, 122)")
      profiles = stored_profiles()
      check_expected!({name, expected}, profiles)
      if not Map.has_key?(profiles, name), do: Repo.rollback(:stale_revision)
      check_unused!(name)

      setting =
        unwrap(
          Settings.persist(
            Config.setting(),
            Map.delete(profiles, name),
            actor_id,
            "system_one_setup"
          )
        )

      {setting, nil}
    end)
  end

  defp check_unused!(name) do
    used =
      for profile <- Connections.stored_document()["intents"] || [],
          opts = get_in(profile, ["strategy", "opts"]) || %{},
          opts["profile"] == name or opts["judge"] == name,
          do: profile["name"]

    extraction = Settings.current_values(["extract.decisions"])["extract.decisions"]

    if extraction["profile"] == name,
      do:
        Repo.rollback(
          "This judge is referenced by hybrid extraction. Clear that connection before deleting it."
        )

    if Repo.exists?(
         from c in Ixway.Routing.Intelligence.Campaign,
           where: c.phase != "stopped" and fragment("?->>'profile' = ?", c.config, ^name)
       ),
       do:
         Repo.rollback("This judge is used by an experiment. Stop it before deleting the judge.")

    if used != [],
      do:
        Repo.rollback(
          "This judge is used by routing profiles: #{Enum.join(used, ", ")}. Reassign them before deleting it."
        )
  end

  @doc "The fence a judge is reviewed against: `Ixway.Routing.Intelligence.Config.fingerprint/1` of the stored judge, or nil."
  @spec revision(name :: String.t() | nil) :: String.t() | nil
  def revision(name) when name in [nil, ""], do: nil

  def revision(name) do
    case Map.fetch(Config.profiles(), name) do
      {:ok, profile} -> Config.fingerprint(profile)
      :error -> nil
    end
  end

  @doc "Whether a vault secret named `name` exists, as a judge's credential reference must."
  @spec stored_secret?(name :: String.t()) :: boolean()
  def stored_secret?(name) when is_binary(name), do: Repo.get_by(Secret, name: name) != nil
  def stored_secret?(_name), do: false

  defp blank(value) when value in [nil, ""], do: nil
  defp blank(value), do: value

  @doc """
  Checks a judge form without storing anything: the field refusals `save/2`
  would return, for an editor that stages changes and saves them later.
  It reads no secret and calls no judge.
  """
  @spec check(params :: map()) :: :ok | {:error, term()}
  def check(params) do
    case proposal(Map.delete(params, "credential_value")) do
      {:ok, _name, _profile, _secret} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist(params, actor_id, name, profile, secret, opts) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(81473, 122)")
      profiles = stored_profiles()
      check_expected!(opts[:expected], profiles)
      check_edit!(params, name, profiles)
      secret = if secret, do: unwrap(Secrets.persist(secret, actor_id, "system_one_setup"))
      ensure_secret!(profile)

      setting =
        unwrap(
          Settings.persist(
            Config.setting(),
            Map.put(profiles, name, profile),
            actor_id,
            Keyword.get(opts, :source, "system_one_setup")
          )
        )

      {setting, secret}
    end)
  end

  defp stored_profiles do
    case Repo.get(Setting, Config.setting()) do
      %{value: %{"value" => value}} -> value
      _ -> Config.profiles()
    end
  end

  defp check_expected!(nil, _profiles), do: :ok

  defp check_expected!({original, expected}, profiles) do
    stored =
      case original && Map.fetch(profiles, original) do
        {:ok, profile} -> Config.fingerprint(profile)
        _absent -> nil
      end

    if stored != expected, do: Repo.rollback(:stale_revision)
  end

  defp check_edit!(params, name, profiles) do
    if profiles[name] && params["original_name"] != name,
      do: Repo.rollback("Choose Edit to update an existing judge.")

    if params["original_name"] not in [nil, "", name],
      do: Repo.rollback("A judge name cannot be changed while editing.")
  end

  defp publish({:ok, {setting, secret}}) do
    if secret, do: Secrets.publish(secret)
    Settings.publish(setting)
    {:ok, setting.value["value"]}
  end

  defp publish(error), do: error

  @doc "Converts a saved profile into editor fields with configuration defaults applied."
  @spec form(String.t(), map()) :: map()
  def form(name, profile) do
    profile = Config.with_defaults(profile)
    credential = profile["credential"] || %{}

    profile
    |> Map.merge(%{
      "name" => name,
      "original_name" => name,
      "account_id" => account_id(profile["base_url"]),
      "credential_kind" =>
        cond do
          credential["secret"] -> "secret"
          credential["env"] -> "env"
          true -> "none"
        end,
      "credential_name" => credential["secret"] || credential["env"] || "",
      "cards_json" => Jason.encode!(profile["cards"], pretty: true),
      "input_rate" => profile["rates"]["input"],
      "output_rate" => profile["rates"]["output"],
      "rate_source" => profile["rates"]["source"]
    })
  end

  @doc "Returns initial form values for a new judge profile."
  @spec defaults() :: map()
  def defaults, do: form("", Config.defaults()) |> Map.put("original_name", "")

  @doc "Apply provider onboarding defaults while retaining the rest of the operator's draft."
  @spec draft(params :: map(), previous :: map()) :: map()
  def draft(params, previous) do
    params = Map.merge(previous, params) |> Map.delete("credential_value")

    if params["provider"] == previous["provider"] do
      params
    else
      Map.merge(params, provider_defaults(params["provider"]))
    end
    |> account_endpoint()
  end

  @doc """
  Copies persisted model-card snapshots into a judge draft for one routing profile.

  Existing cards keep their order and contents, including operator overrides.
  Missing descriptions are reported rather than synthesized from feature flags.
  This pure draft operation neither reads the live catalogue nor saves a setting;
  the normal judge save makes the copied evidence part of its policy revision.
  """
  @spec import_model_cards(map(), String.t(), map()) ::
          {:ok, map(), %{added: non_neg_integer(), missing: [map()]}} | {:error, term()}
  def import_model_cards(params, intent_name, document) do
    with {:ok, cards} <- decode_cards(params["cards_json"]),
         :ok <- validate_cards(cards),
         {:ok, targets} <- card_targets(document, intent_name),
         {:ok, additions, missing} <- imported_cards(document, targets, cards),
         :ok <- validate_cards(cards ++ additions) do
      draft = Map.delete(params, "credential_value")

      draft =
        if additions == [],
          do: draft,
          else: Map.put(draft, "cards_json", Jason.encode!(cards ++ additions, pretty: true))

      {:ok, draft, %{added: length(additions), missing: missing}}
    end
  end

  defp validate_cards(cards) do
    if Config.valid_cards?(cards),
      do: :ok,
      else: card_error("Capability cards must be an array of at most 32 valid, unique cards.")
  end

  defp card_targets(document, name) do
    case Enum.find(Map.get(document, "intents", []), &(&1["name"] == name)) do
      %{"targets" => targets} when is_list(targets) and targets != [] ->
        if Enum.all?(targets, &concrete_target?/1),
          do: {:ok, Enum.uniq_by(targets, &Config.target_id/1)},
          else: card_error("Choose a routing profile with exact backend and model targets.")

      _ ->
        card_error("Choose an existing routing profile with model targets.")
    end
  end

  defp concrete_target?(%{"backend" => backend, "model" => model})
       when is_binary(backend) and backend != "" and is_binary(model) and model != "",
       do: not String.contains?(backend, "*") and not String.contains?(model, "*")

  defp concrete_target?(_), do: false

  defp imported_cards(document, targets, existing) do
    imported = Map.new(document["model_cards"] || [], &{Config.target_id(&1), &1})
    existing = MapSet.new(existing, &Config.target_id/1)

    targets
    |> Enum.reject(&MapSet.member?(existing, Config.target_id(&1)))
    |> Enum.reduce_while({:ok, [], []}, fn target, {:ok, cards, missing} ->
      case imported_card(target, get_in(imported, [Config.target_id(target), "card"])) do
        :missing ->
          {:cont, {:ok, cards, missing ++ [Map.take(target, ~w(backend model))]}}

        {:ok, card} ->
          {:cont, {:ok, cards ++ [card], missing}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp imported_card(_target, nil), do: :missing

  defp imported_card(target, card) do
    {:ok, Map.merge(ModelCard.validate!(card), Map.take(target, ~w(backend model)))}
  rescue
    ArgumentError -> card_error("An imported model card is invalid. Review the model's metadata.")
  end

  defp card_error(message), do: {:error, {:validation, %{"cards_json" => message}}}

  defp provider_defaults("cloudflare"),
    do: %{
      "return_meta" => false,
      "resource_key" => nil,
      "model" => "clef",
      "residency" => "cloud",
      "base_url" => "",
      "account_id" => "",
      "credential_kind" => "env",
      "credential_name" => "CLOUDFLARE_API_TOKEN"
    }

  defp provider_defaults("typesafe"),
    do: %{
      "return_meta" => false,
      "resource_key" => nil,
      "model" => "jev-1.13.0",
      "residency" => "cloud",
      "base_url" => "https://api.typesafe.ai",
      "account_id" => "",
      "credential_kind" => "env",
      "credential_name" => "JEV_API_KEY"
    }

  defp provider_defaults(_),
    do: %{
      "model" => "",
      "base_url" => "",
      "account_id" => "",
      "credential_kind" => "none",
      "credential_name" => ""
    }

  defp account_id(url) when is_binary(url) do
    case Regex.run(~r|/accounts/([a-fA-F0-9]{32})/ai\z|, url) do
      [_, id] -> id
      _ -> ""
    end
  end

  defp account_id(_), do: ""

  defp account_endpoint(%{"provider" => "cloudflare", "account_id" => id} = params)
       when is_binary(id) do
    id = String.trim(id)

    Map.put(
      params,
      "base_url",
      if(id == "", do: "", else: "https://api.cloudflare.com/client/v4/accounts/#{id}/ai")
    )
  end

  defp account_endpoint(params), do: params

  defp proposal(params) do
    params = account_endpoint(params)
    name = String.trim(params["name"] || "")

    with :ok <- validate_name(name),
         {:ok, cards} <- decode_cards(params["cards_json"]),
         {:ok, credential, secret} <- credential(params, name),
         {:ok, profile} <-
           validate_profile(
             Map.merge(admission_params(params), %{
               "enabled" => params["enabled"] in [true, "true"],
               "api_enabled" => params["api_enabled"] in [true, "true"],
               "return_meta" => params["return_meta"] in [true, "true"],
               "resource_key" =>
                 case String.trim(params["resource_key"] || "") do
                   "" -> nil
                   value -> value
                 end,
               "api_key_ids" =>
                 params["api_key_ids"] |> List.wrap() |> Enum.reject(&(&1 == "")) |> Enum.uniq(),
               "provider" => params["provider"],
               "base_url" => params["base_url"],
               "model" => params["model"],
               "residency" => params["residency"],
               "credential" => credential,
               "cards" => cards,
               "threshold" => number(params["threshold"]),
               "answer_threshold" => number(params["answer_threshold"]),
               "timeout_ms" => integer(params["timeout_ms"]),
               "max_age_ms" => integer(params["max_age_ms"]),
               "max_request_bytes" => integer(params["max_request_bytes"]),
               "epoch" => params["epoch"],
               "rates" => rates(params)
             })
           ) do
      {:ok, name, profile, secret}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_name(name) do
    if Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, name),
      do: :ok,
      else:
        {:error,
         {:validation,
          %{
            "name" => "Connection name must contain 1–64 letters, digits, underscores or hyphens."
          }}}
  end

  defp decode_cards(value) when is_binary(value) or is_nil(value) do
    case Jason.decode(value || "[]") do
      {:ok, cards} ->
        {:ok, cards}

      _ ->
        {:error,
         {:validation,
          %{
            "cards_json" =>
              "Capability cards must be valid JSON: an array of backend, model and description objects."
          }}}
    end
  end

  defp decode_cards(_), do: card_error("Capability cards must be valid JSON text.")

  defp validate_profile(profile) do
    case Config.profile(profile) do
      {:ok, normalized} -> {:ok, normalized}
      _ -> {:error, {:validation, Config.validation_errors(profile)}}
    end
  end

  defp admission_params(params) do
    defaults = Config.defaults()

    Map.new(
      ~w(sample_rate max_queue_age_ms max_concurrent calls_per_minute failure_limit reservation_usd daily_budget_usd),
      fn key ->
        value = Map.get(params, key, defaults[key])

        parsed =
          case key do
            "sample_rate" -> number(value)
            key when key in ~w(reservation_usd daily_budget_usd) -> value
            _ -> integer(value)
          end

        {key, parsed}
      end
    )
  end

  defp credential(%{"credential_value" => value}, name) when is_binary(value) and value != "" do
    secret_name =
      "system-one-" <>
        String.slice(String.downcase(name), 0, 35) <>
        "-" <> String.slice(Config.fingerprint(name), 0, 8)

    {:ok, %{"secret" => secret_name},
     %{name: secret_name, purpose: "provider", credential: value}}
  end

  defp credential(%{"credential_kind" => "none"}, _), do: {:ok, nil, nil}

  defp credential(%{"credential_kind" => kind, "credential_name" => name}, _)
       when kind in ~w(env secret) and is_binary(name),
       do: {:ok, %{kind => String.trim(name)}, nil}

  defp credential(_, _),
    do:
      {:error,
       {:validation,
        %{
          "credential_name" =>
            "Choose a credential source and enter its reference, or store a new API key."
        }}}

  defp ensure_secret!(%{"credential" => %{"secret" => name}}) do
    unless Repo.get_by(Secret, name: name),
      do: Repo.rollback("Store the referenced credential first, or enter it in this form.")
  end

  defp ensure_secret!(_), do: :ok

  defp rates(params) do
    if params["input_rate"] in [nil, ""] and params["output_rate"] in [nil, ""],
      do: %{},
      else: %{
        "input" => params["input_rate"],
        "output" => params["output_rate"],
        "source" => params["rate_source"]
      }
  end

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp integer(_), do: nil
  defp number(value) when is_number(value), do: value

  defp number(value) when is_binary(value) do
    case Float.parse(value) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp number(_), do: nil
  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Repo.rollback(reason)
end
