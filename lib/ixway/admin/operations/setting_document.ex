defmodule Ixway.Admin.Operations.SettingDocument do
  @moduledoc """
  Replace, or reset to its default, one structured (JSON-valued) setting:
  backend dispatch allocations, declared route performance, compression
  families, where categories come from, request-class phrases and
  inference-debt downgrade rules.

  Tier 2: the whole document is replaced, so the person reviews it on the
  approval page. See `Ixway.Admin.Operation`.

  `plannable?/1` is the list. It is the settings `setting.change` refuses
  only for being documents (`Ixway.Admin.Operations.SettingChange.exclusion/1`
  is `:document`), less those with a write of their own or a decision only
  the person makes:

    * `routing.system_one.profiles` holds credential references: `judge.put`;
    * `routing.native_batches` consents to provider retention;
    * `intel.model_revision` pins which model weights load, as the host
      references `setting.change` refuses do.

  The value is checked by the setting's own validation (`Ixway.Operator.Settings.cast/2`),
  fenced on the setting's revision and written by
  `Ixway.Operator.Settings.put_checked/5` (or `reset_checked/4`) with source
  `"mcp"`, the Configure pages' own checked write.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Access
  alias Ixway.Admin.Operations.SettingChange
  alias Ixway.Operator.{Refusal, SettingPresentation, Settings}

  @person_only %{
    "routing.system_one.profiles" => "holds judge connections; plan a judge.put instead.",
    "routing.native_batches" =>
      "consents to provider retention of submitted requests; change it in Settings.",
    "intel.model_revision" => "pins which model weights load; change it in Settings."
  }
  @shown_keys 8

  @impl true
  def kind, do: "setting.document"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      ~s(Replace one structured setting: {"key", "value"} with the whole document, or ) <>
        ~s({"key", "reset": true}. Keys: #{Enum.join(keys(), ", ")}. get_settings returns ) <>
        "the current document."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "key" => %{"type" => "string", "enum" => keys()},
        "value" => %{
          "description" => "The whole new document, as get_settings returns it.",
          "type" => ["object", "array"]
        },
        "reset" => %{"type" => "boolean", "description" => "true to go back to the default."}
      },
      "required" => ["key"],
      "additionalProperties" => false
    }

  @doc "The structured settings a plan may replace on any installation."
  @spec keys() :: [String.t()]
  def keys do
    for definition <- Settings.definitions(),
        SettingChange.exclusion(definition.key) == :document,
        not Map.has_key?(@person_only, definition.key),
        do: definition.key
  end

  @doc "Why a plan may not replace `key` now, as a sentence, or nil when it may."
  @spec refusal(key :: term()) :: String.t() | nil
  def refusal(key) when is_map_key(@person_only, key), do: "#{key} #{@person_only[key]}"

  def refusal(key) do
    cond do
      key in keys() -> SettingChange.installation_refusal(key)
      SettingChange.exclusion(key) == nil -> "#{key} is a plain setting; use setting.change."
      true -> SettingChange.refusal(key)
    end
  end

  @impl true
  def cast(%{"key" => key} = args) when is_binary(key) do
    with :ok <- known_keys(args),
         :ok <- static(key) do
      cast_value(key, args)
    end
  end

  def cast(_args), do: {:error, "Name the setting as \"key\"."}

  defp known_keys(args) do
    case Map.keys(args) -- ~w(key value reset) do
      [] -> :ok
      extra -> {:error, "Unknown arguments: #{Enum.join(Enum.sort(extra), ", ")}."}
    end
  end

  defp static(key) do
    cond do
      key in keys() -> :ok
      Map.has_key?(@person_only, key) -> {:error, refusal(key)}
      true -> {:error, refusal(key) || "#{key} is not a structured setting a plan may replace."}
    end
  end

  defp cast_value(key, %{"reset" => true} = args) do
    if Map.has_key?(args, "value"),
      do: {:error, "Pass either \"value\" or \"reset\": true, not both."},
      else: {:ok, %{"key" => key, "reset" => true}}
  end

  defp cast_value(_key, %{"reset" => reset}) when reset != false,
    do: {:error, "\"reset\" must be true or false."}

  defp cast_value(key, %{"value" => raw}) when is_map(raw) or is_list(raw) do
    case Settings.cast(key, raw) do
      {:ok, value} -> {:ok, %{"key" => key, "value" => normalized(value)}}
      {:error, reason} -> {:error, "#{key}: #{Refusal.sentence(reason)}."}
    end
  end

  defp cast_value(key, %{"value" => _raw}),
    do: {:error, "#{key} takes a whole document: an object or a list."}

  defp cast_value(_key, _args), do: {:error, "Pass \"value\", or \"reset\": true."}

  defp normalized(value), do: value |> Jason.encode!() |> Jason.decode!()

  @impl true
  def may_plan?(scope),
    do: Enum.any?(keys(), &permitted?(scope, %{"key" => &1}))

  @impl true
  def permitted?(scope, %{"key" => key}) do
    key in keys() and
      Access.permitted_for?(
        scope,
        Settings.effective_authority(scope, Settings.authority(key)),
        nil
      )
  end

  def permitted?(_scope, _params), do: false

  @impl true
  def describe(_scope, %{"key" => key} = params) do
    with nil <- refusal(key),
         {:ok, value} <- staged(params) do
      setting = setting(key)
      current = normalized(setting.value)
      after_value = if value == :reset, do: :reset, else: normalized(value)

      if after_value == current do
        {:error, "#{key} already reads that way."}
      else
        {:ok,
         %{
           label:
             if(value == :reset,
               do: "Reset structured setting",
               else: "Replace structured setting"
             ),
           target: "#{setting.label} (#{key})",
           before: shape(current),
           after: if(value == :reset, do: "default", else: shape(after_value)),
           consequences:
             [difference(current, after_value)] ++
               SettingPresentation.review_consequences(setting, value),
           fence: Settings.revision(key),
           egress: []
         }}
      end
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def describe(_scope, _params), do: {:error, "Name the setting as \"key\"."}

  defp staged(%{"reset" => true}), do: {:ok, :reset}

  defp staged(%{"key" => key, "value" => raw}) do
    case Settings.cast(key, raw) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, "#{key}: #{Refusal.sentence(reason)}."}
    end
  end

  defp setting(key) do
    definition = Enum.find(Settings.definitions(), &(&1.key == key))
    {:ok, resolved} = Settings.resolve(key)
    Map.merge(definition, resolved)
  end

  defp shape(map) when is_map(map), do: "#{map_size(map)} entries"
  defp shape(list) when is_list(list), do: "#{length(list)} items"
  defp shape(nil), do: "—"
  defp shape(other), do: inspect(other)

  defp difference(_current, :reset), do: "Goes back to the default document."

  defp difference(current, new) when is_map(current) and is_map(new) do
    added = Map.keys(new) -- Map.keys(current)
    removed = Map.keys(current) -- Map.keys(new)
    changed = for {key, value} <- new, Map.has_key?(current, key), current[key] != value, do: key

    [{"Adds", added}, {"removes", removed}, {"changes", changed}]
    |> Enum.reject(fn {_verb, keys} -> keys == [] end)
    |> Enum.map_join("; ", fn {verb, keys} -> "#{verb} #{listed(keys)}" end)
    |> then(&if(&1 == "", do: "Changes nothing at the top level.", else: &1 <> "."))
  end

  defp difference(current, new) when is_list(new),
    do: "Replaces #{shape(current)} with #{shape(new)}."

  defp difference(_current, new), do: "Replaces it with #{shape(new)}."

  defp listed(keys) do
    keys = Enum.sort(keys)
    shown = keys |> Enum.take(@shown_keys) |> Enum.join(", ")

    if length(keys) > @shown_keys,
      do: "#{shown} and #{length(keys) - @shown_keys} more",
      else: shown
  end

  @impl true
  def apply(scope, %{"key" => key} = params, fence) when is_integer(fence) do
    with nil <- refusal(key),
         {:ok, value} <- staged(params),
         {:ok, _resolved} <- scope |> write(key, value, fence) |> refused(key) do
      {:ok,
       %{
         summary:
           if(value == :reset,
             do: "#{key} reset to its default",
             else: "#{key} replaced (#{shape(normalized(value))})"
           )
       }}
    else
      message when is_binary(message) -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, "The plan's fence is not a setting revision."}

  defp refused({:ok, _} = ok, _key), do: ok

  defp refused({:error, :stale_revision}, key),
    do: {:error, "#{key} changed after this plan was made; propose the plan again."}

  defp refused({:error, reason}, key),
    do: {:error, "#{key} was not changed: #{Refusal.sentence(reason)}."}

  defp write(scope, key, :reset, fence), do: Settings.reset_checked(scope, key, fence, "mcp")
  defp write(scope, key, value, fence), do: Settings.put_checked(scope, key, value, fence, "mcp")
end
