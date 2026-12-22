defmodule Ixway.Admin.Operations.JudgePut do
  @moduledoc """
  Create or change a judge connection (Gateway › Routing › Judges): its
  provider, model, endpoint, location, credential reference, thresholds,
  admission limits, declared rates and capability cards.

  Tier 2: an enabled judge makes paid background calls for every routing
  profile that uses it, and sends request content to its endpoint, so the
  person sees the consequence on the approval page. See
  `Ixway.Admin.Operation`.

  ## Arguments

  `name` names the judge. A new name starts from the Judges page's blank
  judge (a compatible endpoint with no origin, Cloud), so it must name a
  provider or an endpoint; an existing name changes it, and every field the
  arguments leave out keeps its saved value. Changing `provider` starts the
  connection fields from that provider's defaults, as the page does.

  The credential is a reference only: `{"secret": name}` for a vault secret
  (`request_credential_entry` stores one), `{"env": name}` on a self-run
  install, or `null` for an endpoint that needs none. A key value is never
  accepted. `cards` replaces the capability cards; `import_cards_from` names
  a routing profile whose models' cards are appended from their model specs,
  as the page's import does.

  ## Checks, fence and write

  The judge is checked by the page's own validation
  (`Ixway.Operator.SystemOneProfiles.check/1`). On a managed install the
  endpoint must pass `Ixway.EgressGuard` and the credential must be a vault
  secret. The fence is the stored judge's revision
  (`Ixway.Operator.SystemOneProfiles.revision/1`), or `"absent"` for a new
  name, and the write is `Ixway.Operator.SystemOneProfiles.put_checked/5`,
  the Judges page's own path.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.SettingChange
  alias Ixway.EgressGuard
  alias Ixway.Gateway.Routing.SystemOne
  alias Ixway.ManagedPolicy
  alias Ixway.Operator.{Connections, Settings, SystemOneProfiles}
  alias Ixway.Routing.Intelligence.Config

  @absent "absent"
  @max_cards 32

  # Plan fields that are the page form's own fields, as typed values.
  @booleans ~w(enabled api_enabled return_meta)
  @integers ~w(timeout_ms max_age_ms max_request_bytes max_queue_age_ms max_concurrent
               calls_per_minute failure_limit)
  @numbers ~w(threshold answer_threshold sample_rate)
  @texts ~w(model base_url account_id epoch resource_key reservation_usd daily_budget_usd)
  @enums %{"provider" => ~w(typesafe endpoint cloudflare), "residency" => ~w(cloud local)}
  @structured ~w(credential rates cards import_cards_from api_key_ids)
  @fields ["name"] ++
            @booleans ++ @integers ++ @numbers ++ @texts ++ Map.keys(@enums) ++ @structured

  # What the review names, in the Judges page's words.
  @labels [
    {"enabled", "Enabled"},
    {"provider", "Provider"},
    {"model", "Model"},
    {"base_url", "Endpoint"},
    {"residency", "Location"},
    {"credential_kind", "Credential source"},
    {"credential_name", "Credential"},
    {"api_enabled", "Public API"},
    {"api_key_ids", "Keys allowed to call the judge's API"},
    {"return_meta", "Retain runtime identity and timings"},
    {"resource_key", "Physical resource binding"},
    {"threshold", "Candidate threshold"},
    {"answer_threshold", "Answer threshold"},
    {"max_age_ms", "Evidence freshness (ms)"},
    {"timeout_ms", "Timeout (ms)"},
    {"max_request_bytes", "Maximum evaluation bytes"},
    {"epoch", "Policy epoch"},
    {"sample_rate", "Sampling rate"},
    {"max_queue_age_ms", "Maximum queued age (ms)"},
    {"max_concurrent", "Concurrent calls"},
    {"calls_per_minute", "Calls per minute"},
    {"failure_limit", "Errors before suppression"},
    {"reservation_usd", "Reservation per call"},
    {"daily_budget_usd", "Daily budget"},
    {"input_rate", "Input rate"},
    {"output_rate", "Output rate"},
    {"rate_source", "Rate source"},
    {"cards_json", "Capability cards"}
  ]

  @impl true
  def kind, do: "judge.put"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Create or change a judge (Routing › Judges): name, provider, model, base_url, " <>
        ~s(residency, credential \({"secret"} or {"env"} reference\), thresholds, limits, ) <>
        "rates and capability cards. Omitted fields keep their saved values."

  @impl true
  def input_schema do
    integer = %{"type" => "integer", "minimum" => 1}
    number = %{"type" => "number"}

    card = %{
      "type" => "object",
      "required" => ["backend", "model", "description"],
      "additionalProperties" => false,
      "properties" => %{
        "backend" => %{"type" => "string"},
        "model" => %{"type" => "string"},
        "description" => %{
          "type" => "string",
          "description" => "What the model is good and bad at, up to 2,000 bytes."
        }
      }
    }

    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["name"],
      "properties" =>
        %{
          "name" => %{
            "type" => "string",
            "pattern" => "^[A-Za-z0-9_-]{1,64}$",
            "description" => "The judge's name, as a routing profile's judge option names it."
          },
          "provider" => %{"type" => "string", "enum" => @enums["provider"]},
          "residency" => %{
            "type" => "string",
            "enum" => @enums["residency"],
            "description" => "cloud, or local when the endpoint runs on your own hardware."
          },
          "model" => %{"type" => "string", "description" => "A pinned model version."},
          "base_url" => %{
            "type" => "string",
            "description" => "The endpoint origin, for the endpoint provider."
          },
          "account_id" => %{
            "type" => "string",
            "description" => "The Cloudflare account id; the endpoint is derived from it."
          },
          "credential" => %{
            "description" =>
              "A reference to the judge's key: {\"secret\": name} for a vault secret, " <>
                "{\"env\": name} on a self-run install, or null for none. Never a key value.",
            "oneOf" => [
              ref_schema("secret"),
              ref_schema("env"),
              %{"type" => "null"}
            ]
          },
          "rates" => %{
            "description" =>
              "Declared USD per million tokens and where they come from, or null to clear.",
            "oneOf" => [
              %{
                "type" => "object",
                "required" => ["input", "output", "source"],
                "additionalProperties" => false,
                "properties" => %{
                  "input" => %{"type" => "string"},
                  "output" => %{"type" => "string"},
                  "source" => %{"type" => "string"}
                }
              },
              %{"type" => "null"}
            ]
          },
          "cards" => %{
            "type" => "array",
            "maxItems" => @max_cards,
            "items" => card,
            "description" =>
              "Replaces the capability cards: one per backend/model the judge rates."
          },
          "import_cards_from" => %{
            "type" => "string",
            "description" =>
              "A routing profile whose models' cards are appended from their model specs."
          },
          "api_key_ids" => %{
            "type" => "array",
            "items" => %{"type" => "string", "format" => "uuid"},
            "maxItems" => 256
          },
          "reservation_usd" => %{"type" => "string"},
          "daily_budget_usd" => %{"type" => "string"},
          "epoch" => %{"type" => "string"},
          "resource_key" => %{"oneOf" => [%{"type" => "string"}, %{"type" => "null"}]}
        }
        |> Map.merge(Map.new(@booleans, &{&1, %{"type" => "boolean"}}))
        |> Map.merge(Map.new(@integers, &{&1, integer}))
        |> Map.merge(Map.new(@numbers, &{&1, number}))
    }
  end

  defp ref_schema(kind),
    do: %{
      "type" => "object",
      "required" => [kind],
      "additionalProperties" => false,
      "properties" => %{kind => %{"type" => "string"}}
    }

  # ── cast ──

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, name} <- name(args["name"]) do
      args
      |> Map.delete("name")
      |> Enum.reduce_while({:ok, %{"name" => name}}, &cast_field/2)
    end
  end

  def cast(_args), do: {:error, "Pass the judge's fields as an object."}

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] -> :ok
      unknown -> {:error, "Unknown field: #{unknown |> Enum.sort() |> Enum.join(", ")}."}
    end
  end

  defp name(name) when is_binary(name) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, name),
      do: {:ok, name},
      else: {:error, "Name the judge with 1–64 letters, digits, underscores or hyphens."}
  end

  defp name(_name), do: {:error, "Name the judge, such as jev."}

  defp cast_field({field, value}, {:ok, acc}) do
    case field(field, value) do
      {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp field(field, value) when field in @booleans and is_boolean(value), do: {:ok, value}

  defp field(field, _value) when field in @booleans,
    do: {:error, "Give #{field} as true or false."}

  defp field(field, value) when field in @integers and is_integer(value), do: {:ok, value}

  defp field(field, _value) when field in @integers,
    do: {:error, "Give #{field} as a whole number."}

  defp field(field, value) when field in @numbers and is_number(value), do: {:ok, value}
  defp field(field, _value) when field in @numbers, do: {:error, "Give #{field} as a number."}

  defp field("resource_key", nil), do: {:ok, nil}

  defp field(field, value) when field in @texts and is_binary(value),
    do: {:ok, String.trim(value)}

  defp field(field, _value) when field in @texts, do: {:error, "Give #{field} as text."}

  defp field(field, value) when is_map_key(@enums, field) do
    if value in @enums[field],
      do: {:ok, value},
      else: {:error, "Give #{field} as one of #{Enum.join(@enums[field], ", ")}."}
  end

  defp field("credential", nil), do: {:ok, nil}

  defp field("credential", %{} = ref) when map_size(ref) == 1 do
    case Enum.to_list(ref) do
      [{kind, name}] when kind in ~w(secret env) and is_binary(name) and name != "" ->
        {:ok, %{kind => String.trim(name)}}

      _other ->
        credential_error()
    end
  end

  defp field("credential", _value), do: credential_error()

  defp field("rates", nil), do: {:ok, nil}

  defp field("rates", %{"input" => input, "output" => output, "source" => source} = rates)
       when map_size(rates) == 3 and is_binary(input) and is_binary(output) and is_binary(source),
       do: {:ok, rates}

  defp field("rates", _value),
    do: {:error, "Give rates as {\"input\", \"output\", \"source\"} (USD per million), or null."}

  defp field("cards", cards) when is_list(cards) and length(cards) <= @max_cards do
    if Enum.all?(cards, &card?/1),
      do: {:ok, Enum.map(cards, &Map.take(&1, ~w(backend model description)))},
      else:
        {:error,
         "Give each card as {\"backend\", \"model\", \"description\"}, each a non-empty text."}
  end

  defp field("cards", _cards),
    do: {:error, "Give cards as a list of at most #{@max_cards} cards."}

  defp field("import_cards_from", name) when is_binary(name) and name != "", do: {:ok, name}

  defp field("import_cards_from", _name),
    do: {:error, "Name the routing profile to import cards from."}

  defp field("api_key_ids", ids) when is_list(ids) do
    if Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
      do: {:ok, Enum.uniq(ids)},
      else: {:error, "Give api_key_ids as key ids (UUIDs)."}
  end

  defp field("api_key_ids", _ids), do: {:error, "Give api_key_ids as a list of key ids."}

  defp credential_error,
    do:
      {:error,
       "Give credential as {\"secret\": name} (request_credential_entry stores one), " <>
         "{\"env\": name} on a self-run install, or null. Never a key value."}

  defp card?(%{"backend" => backend, "model" => model, "description" => description} = card),
    do:
      Map.keys(card) -- ~w(backend model description) == [] and
        Enum.all?([backend, model, description], &(is_binary(&1) and String.trim(&1) != ""))

  defp card?(_card), do: false

  # ── permitted?, describe ──

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def permitted?(scope, _params),
    do:
      Ixway.Access.permitted_for?(
        scope,
        Settings.effective_authority(scope, Settings.authority(Config.setting())),
        nil
      )

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, %{"name" => name} = params, prior) do
    saved = SystemOneProfiles.revision(name) && saved_form(name)
    document = Operations.planned_topology(prior)

    with nil <- SettingChange.installation_refusal(Config.setting()),
         {:ok, form, imported} <- build(saved, params, document),
         :ok <- checked(SystemOneProfiles.check(form)),
         :ok <- credential_ready(form),
         :ok <- egress(form),
         :ok <- changed(saved, form) do
      {:ok,
       %{
         label: if(saved, do: "Change judge", else: "Create judge"),
         target: "judge #{name}",
         before: text(saved),
         after: text(form),
         consequences: consequences(saved, form, imported, document),
         fence: %{"judge" => name, "revision" => SystemOneProfiles.revision(name) || @absent},
         egress: List.wrap(host(form))
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  defp saved_form(name) do
    case Config.fetch(name) do
      {:ok, profile} -> SystemOneProfiles.form(name, profile)
      _missing -> nil
    end
  end

  # The judge form as it will be saved: the saved one (or the page's blank
  # one) with each given field applied, in the form's own spelling.
  defp build(saved, %{"name" => name} = params, document) do
    base =
      case saved do
        nil -> SystemOneProfiles.defaults() |> Map.merge(%{"name" => name, "original_name" => ""})
        form -> form
      end

    base =
      case params["provider"] do
        nil -> base
        provider -> SystemOneProfiles.draft(%{"provider" => provider}, base)
      end

    form =
      params
      |> Map.drop(~w(name provider credential rates cards import_cards_from account_id))
      |> Enum.reduce(base, fn {field, value}, acc -> Map.put(acc, field, value) end)
      |> put_account(params)
      |> put_credential(params)
      |> put_rates(params)
      |> put_cards(params)

    import_cards(form, params["import_cards_from"], document)
  end

  defp put_account(form, %{"account_id" => id}),
    do: SystemOneProfiles.draft(%{"account_id" => id}, form)

  defp put_account(form, _params), do: form

  defp put_credential(form, %{"credential" => nil}),
    do: Map.merge(form, %{"credential_kind" => "none", "credential_name" => ""})

  defp put_credential(form, %{"credential" => ref}) do
    [{kind, name}] = Enum.to_list(ref)
    Map.merge(form, %{"credential_kind" => kind, "credential_name" => name})
  end

  defp put_credential(form, _params), do: form

  defp put_rates(form, %{"rates" => nil}),
    do: Map.merge(form, %{"input_rate" => nil, "output_rate" => nil, "rate_source" => nil})

  defp put_rates(form, %{"rates" => rates}),
    do:
      Map.merge(form, %{
        "input_rate" => rates["input"],
        "output_rate" => rates["output"],
        "rate_source" => rates["source"]
      })

  defp put_rates(form, _params), do: form

  defp put_cards(form, %{"cards" => cards}),
    do: Map.put(form, "cards_json", Jason.encode!(cards, pretty: true))

  defp put_cards(form, _params), do: form

  defp import_cards(form, nil, _document), do: {:ok, form, nil}

  defp import_cards(form, profile, document) do
    case SystemOneProfiles.import_model_cards(form, profile, document) do
      {:ok, form, summary} -> {:ok, form, Map.put(summary, :profile, profile)}
      {:error, reason} -> checked({:error, reason})
    end
  end

  defp checked(:ok), do: :ok

  defp checked({:error, {:validation, errors}}),
    do: {:error, errors |> Map.values() |> Enum.join(" ")}

  defp checked({:error, message}) when is_binary(message), do: {:error, message}
  defp checked({:error, _reason}), do: {:error, "The judge is not valid."}

  defp credential_ready(%{"credential_kind" => "secret", "credential_name" => name}) do
    if SystemOneProfiles.stored_secret?(name),
      do: :ok,
      else:
        {:error,
         "No vault secret is named #{name}. Store the key first with request_credential_entry, " <>
           "then name the secret it returns."}
  end

  defp credential_ready(%{"credential_kind" => "env"}) do
    if ManagedPolicy.managed?(),
      do: {:error, "Name a vault secret: environment variables are the host's on this install."},
      else: :ok
  end

  defp credential_ready(_form), do: :ok

  defp egress(form) do
    url = form["base_url"]

    if ManagedPolicy.managed?() and is_binary(url) and url != "" do
      case EgressGuard.check_url(url) do
        :ok -> :ok
        {:error, reason} -> {:error, "The judge's endpoint is refused: " <> reason}
      end
    else
      :ok
    end
  end

  defp changed(nil, _form), do: :ok

  defp changed(saved, form),
    do:
      if(changes(saved, form) == [],
        do: {:error, "The judge already reads that way."},
        else: :ok
      )

  defp changes(saved, form) do
    for {field, label} <- @labels, text(saved[field]) != text(form[field]), do: label
  end

  defp consequences(saved, form, imported, document) do
    users = users(form["name"], document)

    Enum.filter(
      [
        saved && "Changes: #{Enum.join(changes(saved, form), ", ")}.",
        (enabled?(form) and not (saved != nil and enabled?(saved))) &&
          "Enabled, it makes paid background evaluations for every routing profile that " <>
            "uses it, including in Shadow.",
        enabled?(form) && host(form) &&
          "Each evaluation sends up to #{form["max_request_bytes"]} bytes of the request's " <>
            "content to #{host(form)}.",
        imported && imported_text(imported),
        if(users == [],
          do:
            "No routing profile uses this judge yet: set a profile's strategy to system_one " <>
              "with its profile option #{form["name"]}.",
          else: "Used by routing profiles: #{Enum.join(users, ", ")}."
        )
      ],
      &is_binary/1
    )
  end

  defp imported_text(%{added: added, missing: missing, profile: profile}) do
    "Imported #{added} card(s) from #{profile}" <>
      if(missing == [],
        do: ".",
        else:
          "; no model spec description for " <>
            Enum.map_join(missing, ", ", &"#{&1["backend"]}/#{&1["model"]}") <> "."
      )
  end

  # The document's profiles whose System One strategy names this judge.
  defp users(name, document) do
    for intent <- document["intents"] || [],
        get_in(intent, ["strategy", "module"]) == inspect(SystemOne),
        get_in(intent, ["strategy", "opts", "profile"]) == name,
        do: intent["name"]
  end

  defp enabled?(form), do: form["enabled"] in [true, "true"]

  defp host(%{"provider" => "typesafe"}), do: "api.typesafe.ai"

  defp host(%{"base_url" => url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _no_host -> nil
    end
  end

  defp host(_form), do: nil

  defp text(nil), do: "—"

  defp text(%{} = form) do
    cards = form["cards_json"] |> to_string() |> Jason.decode() |> elem_list()

    [
      if(enabled?(form), do: "on", else: "off"),
      "#{form["provider"]} #{form["model"]}",
      form["residency"],
      "threshold #{form["threshold"]}",
      "#{length(cards)} card(s)"
    ]
    |> Enum.join(" · ")
  end

  defp text(true), do: "on"
  defp text(false), do: "off"
  defp text(value) when is_binary(value), do: value
  defp text(value) when is_list(value), do: Enum.join(value, ",")
  defp text(value), do: to_string(value)

  defp elem_list({:ok, list}) when is_list(list), do: list
  defp elem_list(_other), do: []

  # ── apply ──

  @impl true
  def apply(scope, %{"name" => name} = params, %{"judge" => name, "revision" => fence}) do
    revision = SystemOneProfiles.revision(name) || @absent
    saved = if fence == @absent, do: nil, else: saved_form(name)

    with :ok <- fenced(revision, fence),
         {:ok, form, _imported} <- build(saved, params, Connections.stored_document()) do
      original = if fence == @absent, do: nil, else: name
      expected = if fence == @absent, do: nil, else: fence

      case SystemOneProfiles.put_checked(scope, original, form, expected, "mcp") do
        {:ok, _profiles} -> {:ok, %{summary: "Saved judge #{name}: #{text(form)}."}}
        {:error, :stale_revision} -> {:error, :stale_revision}
        {:error, reason} when is_atom(reason) -> {:error, reason}
        {:error, reason} -> checked({:error, reason})
      end
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp fenced(fence, fence), do: :ok
  defp fenced(_revision, _fence), do: {:error, :stale_revision}

  @doc "The judges a routing profile may name: stored ones and those `prior` operations create."
  @spec judges(prior :: [map()]) :: [String.t()]
  def judges(prior) do
    planned = for %{"kind" => "judge.put", "params" => %{"name" => name}} <- prior, do: name
    (Map.keys(Config.profiles()) ++ planned) |> Enum.uniq() |> Enum.sort()
  end
end
