defmodule IxwayWeb.Configure.ProvidersModels do
  @moduledoc """
  The models table and Model specs on Gateway › Providers & Models: what one
  model on one backend is set to, and the staged change to it.

  A model's change is one `IxwayWeb.Configure.ReviewObject`, keyed
  `"model:<backend>/<model>"`, so the review bar counts it and Save writes it
  with the rest of the page (ADR-0248 decision 2). Its payload holds the fields
  it changes and the model's state when it was staged; `commit/2` writes
  through `Ixway.Operator.GatewayChanges.save_model_change/5`, which re-checks
  the viewer's authority and refuses under the topology lock if that state
  has moved since. A control-MCP plan enabling models writes through the same
  module, and the state, review revision and consequence text come from it.

  The fields a change may carry:

  * `enabled`: whether the backend serves the model (its `models` list);
  * `class`: the declared quality class, `""` for none;
  * `capabilities`: the declared capabilities;
  * `profile`: deployment facts (`model_profiles`), self-hosted models only;
  * `settings`: the model's concurrency cap and reasoning default
    (`model_settings`, ADR-0272);
  * `model_card`: `true` to keep the catalogue's description of the model.

  Declared performance is not here: it is the `routing.profiles` setting,
  staged as a setting value beside these changes.
  """

  @behaviour IxwayWeb.Configure.ReviewObject

  alias Ixway.Operator.GatewayChanges

  @profile_fields ~w(revision quantization context_tokens prefill_tps decode_tps load_ms source_ref)
  @classes [{"Light", "light"}, {"Standard", "standard"}, {"Frontier", "frontier"}]
  @setting_fields ~w(max_in_flight reasoning_effort thinking thinking_budget)

  @doc "The fields of a model's settings (ADR-0272)."
  @spec setting_fields() :: [String.t()]
  def setting_fields, do: @setting_fields

  @doc "The deployment-fact fields of a self-hosted model."
  @spec profile_fields() :: [String.t()]
  def profile_fields, do: @profile_fields

  @doc "The quality classes, least capable first, as `{label, value}`."
  @spec classes() :: [{String.t(), String.t()}]
  def classes, do: @classes

  @doc "A quality class value in the reader's words."
  @spec class_label(class :: String.t() | nil) :: String.t()
  def class_label(class) do
    Enum.find_value(@classes, "No class", fn {label, value} -> value == class && label end)
  end

  @doc "The draft key of a model's change."
  @spec key(backend :: String.t(), model :: String.t()) :: String.t()
  def key(backend, model), do: "model:" <> backend <> "/" <> model

  @doc "The staged changes in a page draft, by `{backend, model}`."
  @spec staged(draft :: map()) :: %{{String.t(), String.t()} => map()}
  def staged(draft) do
    for {_key, %{object: __MODULE__, payload: payload}} <- draft, into: %{} do
      {{payload.backend, payload.model}, payload.changes}
    end
  end

  @doc "One model's state in `document` (`Ixway.Operator.GatewayChanges.model_state/3`)."
  @spec state(document :: map(), backend :: String.t(), model :: String.t()) :: map() | nil
  defdelegate state(document, backend_id, model), to: GatewayChanges, as: :model_state

  @doc """
  Merges `fields` into the change staged for a model, and returns the change
  to stage, or `:unchanged` when every field is back at its stored value.
  """
  @spec change(
          document :: map(),
          backend :: String.t(),
          model :: String.t(),
          staged :: map(),
          fields :: map()
        ) :: {:ok, map()} | :unchanged | {:error, String.t()}
  def change(document, backend, model, staged, fields) do
    case state(document, backend, model) do
      nil ->
        {:error, "#{backend} no longer exists. Reload Providers & Models."}

      before ->
        changes =
          staged
          |> Map.merge(Map.take(fields, ~w(enabled class capabilities model_card)))
          |> merge_profile(fields["profile"])
          |> merge_settings(fields["settings"])
          |> Enum.reject(fn {field, value} -> unchanged?(field, value, before) end)
          |> Map.new()

        if changes == %{},
          do: :unchanged,
          else:
            {:ok,
             %{
               key: key(backend, model),
               object: __MODULE__,
               payload: %{backend: backend, model: model, before: before, changes: changes},
               revision: GatewayChanges.model_review_revision(document, backend, model)
             }}
    end
  end

  defp merge_profile(changes, profile) when is_map(profile) do
    current = Map.get(changes, "profile", %{})

    Map.put(
      changes,
      "profile",
      Map.merge(current, Map.take(profile, ["clear_calibration" | @profile_fields]))
    )
  end

  defp merge_profile(changes, _none), do: changes

  defp merge_settings(changes, settings) when is_map(settings) do
    current = Map.get(changes, "settings", %{})
    Map.put(changes, "settings", Map.merge(current, Map.take(settings, @setting_fields)))
  end

  defp merge_settings(changes, _none), do: changes

  defp unchanged?("profile", profile, before) do
    Enum.all?(profile, fn {field, value} ->
      text(value) == Map.get(before["profile"], field, "")
    end)
  end

  defp unchanged?("settings", settings, before) do
    Enum.all?(settings, fn {field, value} ->
      text(value) == Map.get(before["settings"], field, "")
    end)
  end

  defp unchanged?("capabilities", caps, before),
    do: Enum.sort(caps) == Enum.sort(before["capabilities"])

  defp unchanged?(field, value, before), do: value == before[field]

  @impl true
  def review_entry(%{
        payload: %{backend: backend, model: model, before: before, changes: changes}
      }) do
    %{
      label: model <> " on " <> backend,
      scope: "Instance",
      before: describe(before, changes),
      after: describe(Map.merge(before, changes, &merge_value/3), changes),
      consequences: GatewayChanges.model_consequences(changes, before)
    }
  end

  defp merge_value(field, old, new) when field in ["profile", "settings"], do: Map.merge(old, new)
  defp merge_value(_field, _old, new), do: new

  # Only the fields the change touches, in table order.
  defp describe(state, changes) do
    ~w(enabled class capabilities profile settings model_card)
    |> Enum.filter(&Map.has_key?(changes, &1))
    |> Enum.map_join(" · ", &describe_field(&1, state, changes))
  end

  defp describe_field("enabled", state, _changes),
    do: if(state["enabled"], do: "On", else: "Off")

  defp describe_field("class", state, _changes), do: class_label(state["class"])

  defp describe_field("model_card", state, _changes),
    do: if(state["model_card"], do: "catalogue description kept", else: "no description")

  defp describe_field("capabilities", %{"capabilities" => []}, _changes), do: "no capabilities"

  defp describe_field("capabilities", state, _changes),
    do: Enum.join(state["capabilities"], ", ")

  defp describe_field("profile", state, changes) do
    (@profile_fields ++ ["clear_calibration"])
    |> Enum.filter(&Map.has_key?(changes["profile"], &1))
    |> Enum.map_join(", ", &"#{profile_label(&1)} #{blank(state["profile"][&1])}")
  end

  defp describe_field("settings", state, changes) do
    @setting_fields
    |> Enum.filter(&Map.has_key?(changes["settings"], &1))
    |> Enum.map_join(", ", &"#{setting_label(&1)} #{blank(state["settings"][&1])}")
  end

  defp blank(value), do: if(text(value) == "", do: "—", else: text(value))

  @doc "A deployment fact's label."
  @spec profile_label(field :: String.t()) :: String.t()
  def profile_label("revision"), do: "Weights revision"
  def profile_label("quantization"), do: "Quantization"
  def profile_label("context_tokens"), do: "Context window"
  def profile_label("prefill_tps"), do: "Prefill tok/s"
  def profile_label("decode_tps"), do: "Decode tok/s"
  def profile_label("load_ms"), do: "Cold load ms"
  def profile_label("source_ref"), do: "Measurement source"
  def profile_label("clear_calibration"), do: "Imported calibration removed"

  @doc "A model setting's label."
  @spec setting_label(field :: String.t()) :: String.t()
  def setting_label("max_in_flight"), do: "Max in flight"
  def setting_label("reasoning_effort"), do: "Default reasoning effort"
  def setting_label("thinking"), do: "Default extended thinking"
  def setting_label("thinking_budget"), do: "Thinking budget"

  @impl true
  def commit(scope, %{payload: payload, revision: revision}) do
    GatewayChanges.save_model_change(
      scope,
      payload.backend,
      payload.model,
      payload.changes,
      revision
    )
  end

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])
  defp text(value), do: to_string(value)
end
