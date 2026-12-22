defmodule Ixway.Execution.ProjectPresentation do
  @moduledoc """
  The words a project change is reviewed in: the address a name suggests,
  why an address was refused, a model list, and what an envelope change does.

  Settings › Access › Projects and the control-MCP plan operations
  (`Ixway.Admin.Operations.ProjectCreate`, `ProjectModelsAdd`) both read
  these, so a page and a plan state one consequence text (ADR-0281
  decision 5).
  """

  alias Ixway.Execution.ProjectProfiles
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Operator.{Refusal, SettingPresentation}

  @doc "The address (slug) a project name suggests: lowercase, hyphenated, at most 64 characters."
  @spec slug(name :: term()) :: String.t()
  def slug(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, 64)
    |> String.trim_trailing("-")
  end

  def slug(_name), do: ""

  @doc "One of a project changeset's address errors as a sentence."
  @spec slug_error(error :: {String.t(), keyword()}) :: String.t()
  def slug_error({message, opts}) do
    cond do
      opts[:validation] == :format ->
        "Use lowercase letters, digits and hyphens, starting with a letter or digit."

      opts[:constraint] == :unique ->
        "That address is taken by another project."

      true ->
        "Address " <> Refusal.interpolate({message, opts})
    end
  end

  @doc "A project changeset's errors as sentences, the address's in `slug_error/1`'s words."
  @spec error_sentences(errors :: keyword()) :: [String.t()]
  def error_sentences(errors) when is_list(errors) do
    for {field, error} <- errors do
      case field do
        :slug ->
          slug_error(error)

        field ->
          label = field |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
          label <> " " <> Refusal.interpolate(error) <> "."
      end
    end
  end

  @doc "What creating a project does, beyond the project itself."
  @spec create_consequences() :: [String.t()]
  def create_consequences,
    do: [
      "The project starts with the default envelope: any served model, metadata-only content " <>
        "and no keys or members until they are added."
    ]

  @doc "An envelope's allowed models as the review says them."
  @spec models_text(models :: [String.t()] | nil) :: String.t()
  def models_text(nil), do: "any model"
  def models_text([]), do: "no models"
  def models_text(models), do: Enum.join(models, ", ")

  @doc """
  Every model a configured backend serves, as `{label, key}` with the key in
  the `backend/model` form an envelope stores (`ProjectProfiles.model_key/2`).
  """
  @spec served_models() :: [{String.t(), String.t()}]
  def served_models do
    for backend <- Registry.backends(),
        model <- Backend.served_models(backend),
        id = Backend.id(backend),
        do: {id <> " / " <> model, ProjectProfiles.model_key(id, model)}
  end

  @doc """
  What one staged project change does. `kind` is `:envelope`, `:ceilings` or
  `:profile_add`; `field` the field it writes; `before` the value in force and
  `value` the staged one.
  """
  @spec consequences(kind :: atom(), field :: atom() | nil, before :: term(), value :: term()) ::
          [String.t()]
  def consequences(:envelope, :allowed_models, before, value) do
    dropped =
      if drops?(before, value),
        do: [
          "Built profiles stop routing to a model the envelope drops.",
          "The project's keys are refused a model the envelope drops."
        ],
        else: []

    added =
      if adds?(before, value),
        do: ["The project's keys may request the added models from their next request."],
        else: []

    dropped ++ added
  end

  def consequences(:envelope, :profile_mode, _before, "pick"),
    do: ["The project's built profiles stop routing until build is allowed again."]

  def consequences(:envelope, :credential_rpm_limit, _before, _value),
    do: ["Every key in the project is held to the new ceiling at once."]

  def consequences(:envelope, :observe_only, _before, true),
    do: [
      "The project's keys stop getting routing defaults, compression and caching at once; their requests go upstream as sent."
    ]

  def consequences(:envelope, :privacy_mode, _before, true),
    do: [SettingPresentation.privacy_mode_warning()]

  def consequences(:envelope, :privacy_mode, _before, false),
    do: [
      "The project's keys get labels again for new traffic, and bodies are stored where capture is on. Earlier traffic stays unlabeled."
    ]

  def consequences(:ceilings, :status, _before, "disabled"),
    do: ["The project's keys stop authenticating."]

  def consequences(:profile_add, _field, _before, %{"fallbacks" => fallbacks})
      when map_size(fallbacks) > 0,
      do: [
        "Fallbacks can send the original request to another provider, including in Shadow. Refused generations may still be charged; combined costs remain unallocated. Streamed content is never retried."
      ]

  def consequences(_kind, _field, _before, _value), do: []

  # Any model → a list drops whatever the list leaves out.
  defp drops?(nil, value), do: is_list(value)
  defp drops?(before, nil) when is_list(before), do: false
  defp drops?(before, value) when is_list(before) and is_list(value), do: before -- value != []
  defp drops?(_before, _value), do: false

  defp adds?(before, nil) when is_list(before), do: true
  defp adds?(before, value) when is_list(before) and is_list(value), do: value -- before != []
  defp adds?(_before, _value), do: false
end
