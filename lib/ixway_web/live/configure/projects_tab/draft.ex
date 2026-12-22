defmodule IxwayWeb.Configure.ProjectsTab.Draft do
  @moduledoc "Parses project form changes and prepares review entries without persisting them."

  alias Ixway.Execution.{Project, ProjectPresentation, ProjectProfiles}
  alias Ixway.Gateway.Key

  @tiers [
    {"Metadata", "metadata_only"},
    {"Ephemeral", "ephemeral"},
    {"Timed", "time_boxed"},
    {"Kept", "persistent"}
  ]

  @doc "Lists content retention choices in the order offered by the editor."
  @spec tiers() :: [{String.t(), String.t()}]
  def tiers, do: @tiers

  # Each change is one entry: what it writes, and the before → after the
  # review dialog shows. Staging the value in force removes the entry.
  @doc "Builds a review entry, reports an unchanged value or rejects invalid input."
  @spec entry(state :: map(), project :: Project.t(), change :: String.t(), params :: map()) ::
          {:ok, map() | {:unchanged, String.t()}}
          | :error
          | {:error, :forbidden | {String.t(), String.t()}}
  def entry(_state, project, "allowed_models" = change, params) do
    value =
      case {params["mode"], params["models"]} do
        {"any", _models} -> nil
        {"only", models} when is_list(models) or is_nil(models) -> strings(models)
        _unreadable -> :error
      end

    if value == :error,
      do: :error,
      else:
        envelope_entry(
          project,
          change,
          :allowed_models,
          value,
          "Models it may use",
          &models_text/1
        )
  end

  def entry(_state, project, "profile_mode" = change, %{"value" => value})
      when value in ~w(pick build),
      do:
        envelope_entry(project, change, :profile_mode, value, "Project admins may", &mode_text/1)

  def entry(_state, project, "credential_rpm_limit" = change, params) do
    with {:ok, value} <- project_ceiling(project, change, params["value"]),
         do:
           envelope_entry(
             project,
             change,
             :credential_rpm_limit,
             value,
             "Request rate ceiling",
             &rate_text/1
           )
  end

  def entry(_state, project, "content" = change, %{"tier" => tier} = params) do
    days = if tier == "time_boxed", do: params["days"], else: nil

    with true <- tier in Project.content_tiers(),
         {:ok, days} <- optional_positive(project, change, days) do
      value = %{content_tier: tier, content_days: days}
      before = %{content_tier: project.content_tier, content_days: project.content_days}

      build(
        project,
        change,
        :envelope,
        "Most content it may keep",
        {before, value},
        {content_text(before), content_text(value)}
      )
    else
      false -> :error
      error -> error
    end
  end

  def entry(_state, project, "credential_max_days" = change, params) do
    with {:ok, value} <- project_ceiling(project, change, params["value"]),
         do:
           ceiling_entry(
             project,
             change,
             :credential_max_days,
             value,
             "Key lifetime",
             &days_text/1
           )
  end

  def entry(_state, project, "credential_tpm_limit" = change, params) do
    with {:ok, value} <- project_ceiling(project, change, params["value"]),
         do:
           ceiling_entry(
             project,
             change,
             :credential_tpm_limit,
             value,
             "Tokens per minute",
             &tokens_text/1
           )
  end

  def entry(_state, project, "credential_budget" = change, params) do
    amount = text(params["amount"])

    value =
      case {amount, params["window"]} do
        {"", _window} ->
          {:ok, %{credential_budget_usd: nil, credential_budget_window: nil}}

        {amount, window} when window in ~w(daily weekly monthly) ->
          positive_amount(project, change, amount, window)

        _no_window ->
          {:error, {stage_key(project, change), "Choose the budget's period."}}
      end

    with {:ok, value} <- value do
      before = %{
        credential_budget_usd: project.credential_budget_usd,
        credential_budget_window: project.credential_budget_window
      }

      build(
        project,
        change,
        :ceilings,
        "Budget per key",
        {before, value},
        {budget_text(before), budget_text(value)}
      )
    end
  end

  def entry(_state, project, "credential_allowed_intents" = change, params) do
    value =
      case params["mode"] do
        "all" ->
          {:ok, nil}

        "none" ->
          {:ok, []}

        "selected" ->
          case strings(params["profiles"]) do
            [] -> {:error, {stage_key(project, change), "Choose at least one profile, or All."}}
            names -> {:ok, names}
          end

        _other ->
          :error
      end

    with {:ok, value} <- value,
         do:
           ceiling_entry(
             project,
             change,
             :credential_allowed_intents,
             value,
             "Routing profiles keys may use",
             &profiles_text/1
           )
  end

  def entry(_state, project, "status" = change, %{"value" => value})
      when value in ~w(active disabled),
      do: ceiling_entry(project, change, :status, value, "Project status", &status_text/1)

  def entry(_state, project, "observe_only" = change, %{"value" => value})
      when value in ~w(true false),
      do:
        envelope_entry(
          project,
          change,
          :observe_only,
          value == "true",
          "Observe only",
          &observe_text/1
        )

  def entry(_state, project, "privacy_mode" = change, %{"value" => value})
      when value in ~w(true false),
      do:
        envelope_entry(
          project,
          change,
          :privacy_mode,
          value == "true",
          "Privacy mode",
          &privacy_text/1
        )

  def entry(_state, project, "default_intent" = change, params) do
    value =
      case text(params["value"]) do
        "" -> nil
        name -> name
      end

    build(
      project,
      change,
      :default,
      "Default routing profile",
      {project.default_intent, value},
      {profile_text(project.default_intent), profile_text(value)}
    )
  end

  def entry(state, project, change, %{"key_id" => key_id} = params)
      when change in ~w(key_rpm_limit key_tpm_limit) do
    field = if change == "key_rpm_limit", do: :rpm_limit, else: :tpm_limit

    with %Key{} = key <- Enum.find(state.keys, &(&1.id == key_id and &1.project_id == project.id)),
         {:ok, value} <- positive(project, "#{change}:#{key_id}", params["value"]) do
      label =
        "#{key.name}: " <>
          if(field == :rpm_limit, do: "requests per minute", else: "tokens per minute")

      key_entry = "#{change}:#{key_id}"
      text = if field == :rpm_limit, do: &rate_text/1, else: &tokens_text/1
      before = Map.get(key, field)

      case build(project, key_entry, :key, label, {before, value}, {text.(before), text.(value)}) do
        {:ok, %{kind: :key} = entry} ->
          {:ok,
           Map.merge(entry, %{
             key_name: key.name,
             key_version: key.credential_version,
             field: field,
             scope: "Key"
           })}

        unchanged ->
          unchanged
      end
    else
      nil -> {:error, :forbidden}
      error -> error
    end
  end

  def entry(_state, project, "profile_add", params) do
    models = strings(params["models"])
    class = if params["class"] in ProjectProfiles.classes(), do: params["class"], else: "standard"

    fallbacks =
      if is_map(params["fallbacks"]),
        do: Map.take(params["fallbacks"], ~w(safety capacity)),
        else: %{}

    document = ProjectProfiles.document(project, text(params["suffix"]), class, models, fallbacks)

    fallback_text =
      Enum.map_join(document["fallbacks"] || %{}, "", fn {trigger, target} ->
        " · #{trigger} fallback: #{target["backend"]}/#{target["model"]}"
      end)

    case ProjectProfiles.validate(project, document) do
      :ok ->
        build(
          project,
          "profile:" <> document["name"],
          :profile_add,
          "Build #{document["name"]}",
          {nil, document},
          {"—", "#{class} · " <> Enum.join(models, ", ") <> fallback_text}
        )

      {:error, sentence} ->
        {:error, {stage_key(project, "profile_add"), "Not staged: #{sentence}."}}
    end
  end

  def entry(state, project, "profile_remove", %{"name" => name}) do
    if Enum.any?(state.profiles, &(&1.name == name and &1.project_id == project.id)),
      do:
        with(
          {:ok, %{} = entry} <-
            build(
              project,
              "profile:" <> name,
              :profile_remove,
              "Remove #{name}",
              {name, nil},
              {name, "—"}
            ),
          do: {:ok, Map.put(entry, :value_name, name)}
        ),
      else: {:error, :forbidden}
  end

  def entry(_state, _project, _change, _params), do: :error

  defp envelope_entry(project, change, field, value, label, text),
    do:
      build(
        project,
        change,
        :envelope,
        label,
        {Map.get(project, field), value},
        {text.(Map.get(project, field)), text.(value)},
        field
      )

  defp ceiling_entry(project, change, field, value, label, text),
    do:
      build(
        project,
        change,
        :ceilings,
        label,
        {Map.get(project, field), value},
        {text.(Map.get(project, field)), text.(value)},
        field
      )

  defp build(
         project,
         change,
         kind,
         label,
         {before, value},
         {before_text, after_text},
         field \\ nil
       ) do
    key = stage_key(project, change)

    if same?(before, value) do
      {:ok, {:unchanged, key}}
    else
      {:ok,
       %{
         key: key,
         project_id: project.id,
         project_name: project.name,
         kind: kind,
         field: field,
         label: label,
         scope: "Project",
         value: value,
         before_value: before,
         before: before_text,
         after: after_text,
         revision: project.revision,
         order: order(kind)
       }}
    end
  end

  defp same?(%Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)

  defp same?(%{credential_budget_usd: a} = left, %{credential_budget_usd: b} = right),
    do: left.credential_budget_window == right.credential_budget_window and same?(a, b)

  defp same?(a, b) when is_list(a) and is_list(b), do: Enum.sort(a) == Enum.sort(b)
  defp same?(a, b), do: a == b

  defp order(:envelope), do: 1
  defp order(:ceilings), do: 2
  defp order(:default), do: 4
  defp order(:profile_remove), do: 3
  defp order(:profile_add), do: 3
  defp order(:key), do: 5

  @doc "Names a field in the draft, scoped to a project when one is selected."
  @spec stage_key(project :: Project.t() | nil, change :: String.t()) :: String.t()
  def stage_key(nil, change), do: change
  def stage_key(project, change), do: project.id <> ":" <> change

  defp positive(project, change, value) do
    case Integer.parse(text(value)) do
      {number, ""} when number > 0 ->
        {:ok, number}

      _not_positive ->
        {:error, {stage_key(project, change), "Not staged: enter a whole number above zero."}}
    end
  end

  # A form posts strings; anything else (a forged map or list) reads as blank.
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_value), do: ""

  defp strings(values) when is_list(values),
    do: values |> Enum.filter(&is_binary/1) |> Enum.uniq()

  defp strings(_values), do: []

  defp project_ceiling(project, change, value) do
    if project.id == Project.default_id(),
      do: optional_positive(project, change, value),
      else: positive(project, change, value)
  end

  defp optional_positive(_project, _change, value) when value in [nil, ""], do: {:ok, nil}
  defp optional_positive(project, change, value), do: positive(project, change, value)

  defp positive_amount(project, change, amount, window) do
    case Decimal.parse(String.replace(amount, ~r/[\s$,]/u, "")) do
      {decimal, ""} ->
        if Decimal.compare(decimal, 0) == :gt,
          do: {:ok, %{credential_budget_usd: decimal, credential_budget_window: window}},
          else: {:error, {stage_key(project, change), "Not staged: enter an amount above zero."}}

      _not_money ->
        {:error, {stage_key(project, change), "Not staged: enter an amount, such as 25.00."}}
    end
  end

  ## Text

  defp models_text(models), do: ProjectPresentation.models_text(models)

  @doc "Names the profile selection and creation permissions for the project."
  @spec mode_text(mode :: String.t()) :: String.t()
  def mode_text("build"), do: "pick or build"
  def mode_text(_pick), do: "pick only"

  @doc "Describes a per-minute project request ceiling or the absence of one."
  @spec rate_text(value :: non_neg_integer() | nil) :: String.t()
  def rate_text(nil), do: "No limit"
  def rate_text(value), do: "#{IxwayWeb.Metric.delimit(value)} per minute"

  @doc "Describes a per-minute project token ceiling or the absence of one."
  @spec tokens_text(value :: non_neg_integer() | nil) :: String.t()
  def tokens_text(nil), do: "No limit"
  def tokens_text(value), do: "#{IxwayWeb.Metric.delimit(value)} tokens per minute"

  defp days_text(nil), do: "No limit"
  defp days_text(value), do: "#{value} days"

  defp content_text(%{content_tier: "time_boxed", content_days: days}),
    do: "for #{days || "—"} days"

  defp content_text(%{content_tier: tier}), do: tier_label(tier)

  defp tier_label(tier),
    do: Enum.find_value(@tiers, tier, fn {label, value} -> value == tier && label end)

  defp budget_text(%{credential_budget_usd: nil}), do: "No limit"

  defp budget_text(%{credential_budget_usd: amount, credential_budget_window: window}),
    do: "#{IxwayWeb.Metric.money(amount)} #{window}"

  defp profiles_text(nil), do: "all"
  defp profiles_text([]), do: "none"
  defp profiles_text(names), do: Enum.join(names, ", ")

  defp observe_text(true), do: "on — requests pass through unchanged"
  defp observe_text(_off), do: "off"

  defp privacy_text(true), do: "on — no bodies stored, nothing labeled"
  defp privacy_text(_off), do: "off"

  defp status_text("disabled"), do: "disabled"
  defp status_text(_active), do: "active"

  defp profile_text(nil), do: "none — the organization's applies"
  defp profile_text(name), do: name
end
