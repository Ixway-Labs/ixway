defmodule Ixway.Admin.Operations.LabelingConfigure do
  @moduledoc """
  Configure how labeling runs (Settings › Intelligence › Labeling): the
  backend, the escalation from local fingerprints, the route or model, the
  provider endpoint, the remote ixway gateway and the secret references each
  way reads (`extract.*`, `docs/configure/intelligence.md#labeling-backends`).

  Tier 2: it decides which host receives the text labeling reads and which
  stored credential goes with it. See `Ixway.Admin.Operation` and
  `Ixway.Admin.Operations.SettingGroup`.

  It never changes a content consent. `extract.session_tier`,
  `extract.ephemeral` and every other `configure_privacy` setting stay a
  person's decision in Configure (ADR-0281 decision 7). Session summaries
  and ephemeral labeling default on under ADR-0279; this operation changes
  neither those switches nor per-key/project privacy. The description says
  which consents are on now before a backend is enabled.

  Credentials are named, never carried: each `*_secret` is a stored secret,
  such as one a credential-entry page created. Labeling reads them with
  `Ixway.Operator.Secrets.fetch/1`, whatever their purpose.

  Authority is the settings' own (`configure_intelligence`). On a managed
  installation the endpoint, gateway address and credentials belong to the
  host and are refused; a URL is also checked with `Ixway.EgressGuard` there,
  at planning and at apply.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations.SettingGroup
  alias Ixway.Operator.Settings

  @fields %{
    "backend" => "extract.backend",
    "escalation" => "extract.escalation",
    "model" => "extract.model",
    "base_url" => "extract.base_url",
    "api_key_secret" => "extract.api_key_secret",
    "gateway_url" => "extract.gateway_url",
    "gateway_key_secret" => "extract.gateway_key_secret",
    "classification_key_secret" => "extract.classification_key_secret",
    "thinking" => "extract.thinking"
  }
  @keys @fields |> Map.values() |> Enum.sort()
  @secret_keys ~w(extract.api_key_secret extract.gateway_key_secret extract.classification_key_secret)
  @url_keys ~w(extract.base_url extract.gateway_url)
  @direct ~w(openai anthropic)
  @consents [
    {"extract.session_tier", "session summaries"},
    {"extract.ephemeral", "labeling without stored bodies"}
  ]

  @doc "The settings this operation may change. None is a privacy setting."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @impl true
  def kind, do: "labeling.configure"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Configure how labeling runs: backend (self, openai, anthropic, ladder, off), escalation, " <>
        "model or route, provider endpoint, remote gateway and the stored secrets each reads " <>
        "(request_credential_entry stores one); never pass a key. Content consents are not " <>
        "available."

  @impl true
  def input_schema do
    secret = fn description -> %{"type" => ["string", "null"], "description" => description} end

    %{
      "type" => "object",
      "additionalProperties" => false,
      "minProperties" => 1,
      "properties" => %{
        "backend" => %{
          "type" => "string",
          "enum" => ~w(off self openai anthropic ladder),
          "description" =>
            "self: through this gateway; openai or anthropic: direct to a provider endpoint; " <>
              "ladder: local fingerprints first; off."
        },
        "escalation" => %{
          "type" => "string",
          "enum" => ~w(off self openai anthropic),
          "description" => "Where the ladder sends a turn its fingerprints cannot label."
        },
        "model" => %{
          "type" => ["string", "null"],
          "description" => "Labeling route (through ixway) or provider model ID (direct)."
        },
        "base_url" => %{
          "type" => ["string", "null"],
          "description" => "Provider endpoint for openai or anthropic. It receives labeling text."
        },
        "api_key_secret" => secret.("Stored secret holding the provider endpoint's API key."),
        "gateway_url" => %{
          "type" => ["string", "null"],
          "description" => "Another ixway gateway to label through, instead of this one."
        },
        "gateway_key_secret" =>
          secret.("Stored secret holding an extraction-role key on that gateway."),
        "classification_key_secret" =>
          secret.("Stored secret holding a classification-role key for ladder escalation."),
        "thinking" => %{
          "type" => ["boolean", "null"],
          "description" => "Model reasoning: true, false, or null to inherit."
        }
      }
    }
  end

  @impl true
  def cast(args) when is_map(args) and map_size(args) > 0 do
    with :ok <- known_fields(args) do
      SettingGroup.cast_fields(args, @fields, &cast_field(&1, Map.fetch!(@fields, &1), &2))
    end
  end

  def cast(args) when is_map(args), do: {:error, "Name at least one labeling setting."}
  def cast(_args), do: {:error, "Pass the labeling settings as an object."}

  defp known_fields(args) do
    unknown = Map.keys(args) -- Map.keys(@fields)

    cond do
      unknown == [] ->
        :ok

      Enum.any?(unknown, &(&1 in ~w(session_tier ephemeral sessions consent))) ->
        {:error,
         "Content consents (session summaries, labeling without stored bodies) are a " <>
           "person's decision in Settings › Intelligence, never a plan's."}

      Enum.any?(unknown, &(&1 in ~w(api_key key token credential value))) ->
        {:error,
         "A plan never carries a key. Store it with request_credential_entry and name the " <>
           "secret as api_key_secret, gateway_key_secret or classification_key_secret."}

      true ->
        {:error, "Unknown field: #{Enum.join(Enum.sort(unknown), ", ")}."}
    end
  end

  defp cast_field(field, key, value) when key in @secret_keys,
    do: SettingGroup.secret_name(field, value)

  defp cast_field(field, key, value) when key in @url_keys do
    with {:ok, url} <- SettingGroup.url(field, value) do
      if url, do: SettingGroup.cast_value(field, key, url), else: {:ok, nil}
    end
  end

  defp cast_field("model", _key, nil), do: {:ok, nil}

  defp cast_field("model", key, model) when is_binary(model) do
    model = String.trim(model)

    cond do
      model == "" or String.length(model) > 200 or String.contains?(model, ["\n", "\r"]) ->
        {:error, "Give model as a model, alias or routing profile name."}

      SettingGroup.credential_prefix?(model) ->
        {:error, "model looks like a credential; name the model instead."}

      true ->
        SettingGroup.cast_value("model", key, model)
    end
  end

  defp cast_field("model", _key, _model),
    do: {:error, "Give model as a model, alias or routing profile name."}

  defp cast_field(field, key, value), do: SettingGroup.cast_value(field, key, value)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def permitted?(scope, _params) do
    Enum.all?(@keys, fn key ->
      Settings.authority(key) != :configure_privacy and
        Access.permitted_for?(
          scope,
          Settings.effective_authority(scope, Settings.authority(key)),
          nil
        )
    end)
  end

  @impl true
  def describe(_scope, %{"settings" => changes}) when is_map(changes) and changes != %{} do
    with :ok <- known_keys(changes),
         nil <- SettingGroup.refusal(changes, @secret_keys, @url_keys),
         nil <- effective_egress_refusal(changes) do
      {before, after_} = SettingGroup.rows(changes)

      {:ok,
       %{
         label: "Configure labeling",
         target: "labeling backend",
         before: before,
         after: after_,
         consequences: consequences(changes),
         fence: SettingGroup.fence(@keys),
         egress: egress(changes)
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def describe(_scope, _params), do: {:error, "Name at least one labeling setting."}

  @impl true
  def apply(scope, %{"settings" => changes}, fence) when is_map(changes) and is_map(fence) do
    with :ok <- known_keys(changes),
         nil <- SettingGroup.refusal(changes, @secret_keys, @url_keys),
         nil <- effective_egress_refusal(changes),
         :ok <- SettingGroup.write(scope, changes, fence) do
      {:ok,
       %{
         summary:
           "Labeling settings changed: #{changes |> Map.keys() |> Enum.sort() |> Enum.join(", ")}."
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def apply(_scope, _params, _fence),
    do: {:error, "The plan's fence is not a set of setting revisions."}

  # Params arrive as JSON from storage, so the keys are checked again.
  defp known_keys(changes) do
    if Enum.all?(Map.keys(changes), &(&1 in @keys)),
      do: :ok,
      else: {:error, "This plan names a setting labeling.configure does not change."}
  end

  # A URL the change leaves in force but newly sends labeling to (switching
  # the backend to direct, say) passes the same check as one it sets.
  defp effective_egress_refusal(changes) do
    changes
    |> destinations()
    |> Enum.find_value(fn {key, url} -> SettingGroup.egress_check(key, url) end)
  end

  # Where labeling text goes once the change applies: {setting, url} pairs
  # for a direct provider endpoint or a remote ixway gateway. Through this
  # gateway with no remote address, nothing leaves by labeling's own hand
  # (the route's provider is the gateway's own egress).
  defp destinations(changes) do
    backend = SettingGroup.effective(changes, "extract.backend")
    escalation = SettingGroup.effective(changes, "extract.escalation")

    ways =
      case backend do
        "ladder" -> [escalation]
        way -> [way]
      end

    ways
    |> Enum.flat_map(fn
      way when way in @direct -> ["extract.base_url"]
      "self" -> ["extract.gateway_url"]
      _off -> []
    end)
    |> Enum.flat_map(fn key ->
      case SettingGroup.effective(changes, key) do
        url when is_binary(url) and url != "" -> [{key, url}]
        _ -> []
      end
    end)
  end

  defp egress(changes) do
    changes
    |> destinations()
    |> Enum.map(fn {_key, url} -> SettingGroup.host(url) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp consequences(changes) do
    backend = SettingGroup.effective(changes, "extract.backend")

    [reads(backend), destination(changes, backend), credential(changes, backend), consents()]
    |> Enum.concat(SettingGroup.setting_consequences(changes))
    |> Enum.reject(&is_nil/1)
  end

  defp reads(backend) when backend in [nil, "off"],
    do: "Labeling is off once this applies; nothing is sent for labeling."

  defp reads(_backend) do
    memory =
      if Settings.value!("extract.ephemeral"),
        do:
          "Traffic without stored bodies is labeled from bytes in memory while that consent is on.",
        else:
          "Traffic without stored bodies is not labeled while analysis without stored bodies is off."

    "Labeling sends a digest of real prompt and tool-result text from eligible turns and " <>
      "tool calls to the labeling model and stores what it says. Privacy-mode keys and " <>
      "projects are excluded. " <> memory
  end

  defp destination(changes, backend) do
    case {backend, destinations(changes)} do
      {off, _} when off in [nil, "off"] ->
        nil

      {_backend, []} ->
        "Labeling calls go through this gateway on a labeling key, routed and priced like a " <>
          "client's request."

      {_backend, hosts} ->
        hosts
        |> Enum.map_join(" ", fn
          {"extract.base_url", url} ->
            "Labeling text goes straight to #{SettingGroup.host(url)}; its spend does not " <>
              "reach the ledger."

          {"extract.gateway_url", url} ->
            "Labeling text goes to the ixway gateway at #{SettingGroup.host(url)} instead of " <>
              "this node."
        end)
    end
  end

  defp credential(changes, backend) do
    changes
    |> destinations()
    |> Enum.map(fn
      {"extract.base_url", url} ->
        {SettingGroup.effective(changes, "extract.api_key_secret"), SettingGroup.host(url)}

      {"extract.gateway_url", url} ->
        {gateway_secret(changes, backend), SettingGroup.host(url)}
    end)
    |> Enum.flat_map(fn
      {secret, host} when is_binary(secret) and secret != "" ->
        ["The key stored as #{secret} is sent to #{host} with every labeling call."]

      _none ->
        []
    end)
    |> case do
      [] -> nil
      sentences -> Enum.join(sentences, " ")
    end
  end

  defp gateway_secret(changes, "ladder"),
    do:
      SettingGroup.effective(changes, "extract.classification_key_secret") ||
        SettingGroup.effective(changes, "extract.gateway_key_secret")

  defp gateway_secret(changes, _backend),
    do: SettingGroup.effective(changes, "extract.gateway_key_secret")

  defp consents do
    on = for {key, label} <- @consents, Settings.value!(key) == true, do: label

    case on do
      [] ->
        "Session summaries and labeling without stored bodies stay off: they are separate " <>
          "consents this plan cannot change."

      on ->
        "#{on |> Enum.join(" and ") |> capitalize()} #{if length(on) == 1, do: "is", else: "are"} " <>
          "already allowed, so that content goes to the same backend too. Those consents are " <>
          "not changed by this plan."
    end
  end

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
end
