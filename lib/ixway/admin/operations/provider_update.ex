defmodule Ixway.Admin.Operations.ProviderUpdate do
  @moduledoc """
  Change an existing provider's connection (base URL, label, provider,
  dialect, API prefix, transport encoder), model list, credential reference
  or subscription policy and model selection. Its ID never changes, and a
  plan never removes its credential.

  Tier 2. See `Ixway.Admin.Operation`.

  The credential is named, never carried: `secret` is another stored
  provider secret (a credential-entry page creates one), and `env` an
  environment variable, on a self-run install only, that resolves now. The
  description states the host that will receive the traffic and the
  credential, and how many routing profiles and keys reach the provider. A
  changed base URL, provider or dialect must leave an endpoint that follows
  its transport's convention and, on a managed install, passes
  `Ixway.EgressGuard`, at planning and again at apply.

  Its pricing consequences lead the safety review: a provider is a price
  scope, so the description says which catalogue prices newly match or stop
  matching and which basis settlement will price the backend's requests on
  (`Ixway.Operator.ProviderPricing`).

  It commits through `Ixway.Operator.GatewayChanges.update_provider/5`, the
  same checked writer as the provider form's edit, fenced on the backend
  object's `GatewayChanges.backend_revision/2`: an edit to that backend
  since planning makes it stale, an edit elsewhere in the topology does not.
  It is described against the topology the plan's earlier operations leave
  (`describe/3`), so it can edit a provider an earlier `provider.add`
  connects, and `topology/2` lets later operations see the edit.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.{ProviderAdd, SubscriptionPolicy}
  alias Ixway.Operator.{Connections, GatewayChanges, GatewayEditor}

  @provider ~r/\A[a-z0-9][a-z0-9_]{0,40}\z/
  @connection ~w(dialect api_prefix transport_provider)
  @fields ~w(id base_url label provider dialect api_prefix transport_provider models model_selection secret env subscription)
  @changes @fields -- ["id"]

  @impl true
  def kind, do: "provider.update"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Change an existing provider's base URL, label, provider, dialect, API prefix, transport encoder, " <>
        "model list, credential reference or subscription policy and model selection. The description " <>
        "states what changes for pricing. Name another stored provider secret or, on a self-run install, " <>
        "an environment variable; never pass a key. The ID cannot change."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["id"],
      "properties" => %{
        "id" => %{"type" => "string", "description" => "The provider's backend ID."},
        "base_url" => %{
          "type" => "string",
          "description" =>
            "New endpoint URL. For an OpenAI Chat backend, use the server root or " <>
              "proxy prefix without /v1 (for example https://ollama.com); ixway appends /v1. " <>
              "For Provider-native format, include the provider's API path."
        },
        "label" => %{"type" => "string", "description" => "New display name."},
        "provider" => %{
          "type" => "string",
          "description" =>
            "Catalogue provider type, such as openai or ollama_cloud. It is the backend's price " <>
              "scope: catalogue prices and API-equivalent estimates follow it."
        },
        "dialect" => %{
          "type" => "string",
          "description" =>
            "Wire format for an OpenAI- or Anthropic-compatible endpoint; empty for provider-native."
        },
        "api_prefix" => %{
          "type" => "string",
          "description" =>
            "For dialect openai_chat, the API path when it is not /v1; / for none; empty for the default."
        },
        "transport_provider" => %{
          "type" => "string",
          "description" =>
            "Registered ReqLLM encoder for an alternate provider wire format; empty for none."
        },
        "models" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" =>
            "Replace the model list with these exact model IDs; an empty list follows the provider's catalogue."
        },
        "model_selection" => %{
          "type" => "string",
          "enum" => ~w(all selected),
          "description" =>
            "Set only the subscription policy's model selection: all follows account model discovery, " <>
              "selected keeps the explicit model list. Needs a subscription policy."
        },
        "subscription" => SubscriptionPolicy.schema(),
        "secret" => %{
          "type" => "string",
          "description" => "Name of another stored provider secret to send instead."
        },
        "env" => %{
          "type" => "string",
          "description" => "Environment variable holding the key (self-run installs only)."
        }
      }
    }
  end

  @impl true
  def cast(%{"id" => id} = args) when is_binary(id) and id != "" do
    with :ok <- known_fields(args),
         {:ok, base_url} <- GatewayChanges.plan_base_url(args["base_url"]),
         :ok <- texts(args, ["label" | @connection]),
         :ok <- provider(args),
         {:ok, models} <- models(args),
         :ok <- selection(args),
         {:ok, credential} <- credential(args),
         {:ok, subscription} <- subscription(args),
         :ok <- some_change(args) do
      {:ok,
       %{"id" => id}
       |> Map.merge(if base_url, do: %{"base_url" => base_url}, else: %{})
       |> Map.merge(Map.take(args, ["label", "provider", "model_selection" | @connection]))
       |> Map.merge(models)
       |> Map.merge(credential)
       |> Map.merge(subscription)}
    end
  end

  def cast(args) when is_map(args) do
    with :ok <- known_fields(args), do: {:error, "Name the provider's backend ID."}
  end

  def cast(_args), do: {:error, "Pass the provider's ID and the fields to change as an object."}

  defp subscription(%{"subscription" => value}) do
    with {:ok, policy} <- SubscriptionPolicy.cast(value), do: {:ok, %{"subscription" => policy}}
  end

  defp subscription(_args), do: {:ok, %{}}

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] ->
        :ok

      unknown ->
        if Enum.any?(unknown, &(&1 in ~w(credential key api_key token value))),
          do:
            {:error,
             "A plan never carries a provider key. Store it with request_credential_entry and name the secret."},
          else: {:error, "Unknown field: #{Enum.join(unknown, ", ")}."}
    end
  end

  defp texts(args, fields) do
    case Enum.find(fields, &(not (is_nil(args[&1]) or is_binary(args[&1])))) do
      nil -> :ok
      field -> {:error, "Give #{field} as text."}
    end
  end

  # A backend keeps a provider once it has one: a plan names a catalogue
  # provider type, never clears it.
  defp provider(%{"provider" => provider}) do
    if is_binary(provider) and Regex.match?(@provider, provider),
      do: :ok,
      else: {:error, "Name a catalogue provider type, such as openai or ollama_cloud."}
  end

  defp provider(_args), do: :ok

  defp models(%{"models" => models}) do
    with {:ok, models} <- ProviderAdd.cast_models(models), do: {:ok, %{"models" => models}}
  end

  defp models(_args), do: {:ok, %{}}

  defp selection(%{"model_selection" => selection}) when selection in ~w(all selected), do: :ok

  defp selection(%{"model_selection" => _other}),
    do: {:error, "Give model_selection as all or selected."}

  defp selection(_args), do: :ok

  defp credential(%{"secret" => secret, "env" => env})
       when not is_nil(secret) and not is_nil(env),
       do: {:error, "Name either a stored secret or an environment variable, not both."}

  defp credential(%{"secret" => secret}) when is_binary(secret) and secret != "",
    do: {:ok, %{"secret" => secret}}

  defp credential(%{"env" => env}) when is_binary(env) and env != "",
    do: {:ok, %{"env" => env}}

  defp credential(args) do
    if Map.has_key?(args, "secret") or Map.has_key?(args, "env"),
      do: {:error, "Name the stored provider secret or environment variable."},
      else: {:ok, %{}}
  end

  defp some_change(args) do
    if Enum.any?(@changes, &Map.has_key?(args, &1)),
      do: :ok,
      else: {:error, "Give a field to change: #{Enum.join(@changes, ", ")}."}
  end

  @impl true
  def permitted?(scope, _params), do: GatewayChanges.permitted?(scope)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, %{"id" => id} = params, prior) do
    document = Operations.planned_topology(prior)

    with {:ok, backend} <- existing(document, id),
         :ok <- selection_target(backend, params),
         {:ok, checked} <-
           GatewayChanges.check_update(id, GatewayChanges.plan_edit(backend, params),
             mode: :plan,
             document: document
           ) do
      {:ok, description(id, checked, GatewayChanges.backend_revision(document, id))}
    else
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def topology(document, %{"id" => id} = params) do
    with {:ok, backend} <- existing(document, id),
         do: GatewayEditor.save_backend(document, GatewayChanges.plan_edit(backend, params))
  end

  defp description(id, %{before: before, after: after_edit, document: document}, revision) do
    moved = GatewayChanges.destination(before) != GatewayChanges.destination(after_edit)
    recredentialed = before["auth"] != after_edit["auth"]

    %{
      label: "Change provider",
      target: id,
      before: line(id, before, after_edit),
      after: line(id, after_edit, before),
      consequences: GatewayChanges.update_consequences(before, after_edit, document),
      fence: %{"backend" => id, "revision" => revision},
      egress:
        if(moved or recredentialed or before["subscription"] != after_edit["subscription"],
          do: List.wrap(GatewayChanges.destination_host(after_edit)),
          else: []
        )
    }
  end

  # "<id> → <url>", with each field that differs from the other side's.
  defp line(id, backend, other) do
    differing =
      for {field, text} <- field_texts(),
          backend[field] != other[field],
          do: text.(backend[field])

    Enum.join(
      ["#{id} → #{GatewayChanges.destination(backend) || "provider default"}" | differing],
      " · "
    )
  end

  defp field_texts,
    do: [
      {"label", &"label #{&1 || "—"}"},
      {"provider", &"provider #{&1 || "none"}"},
      {"dialect", &"format #{&1 || "provider-native"}"},
      {"api_prefix", &"path prefix #{&1 || "default"}"},
      {"transport_provider", &"encoder #{&1 || "none"}"},
      {"models", &models_text/1},
      {"auth", &credential_text/1},
      {"subscription", &("subscription " <> SubscriptionPolicy.text(&1))}
    ]

  defp models_text([_ | _] = models), do: "models " <> Enum.join(models, ", ")
  defp models_text(_models), do: "models from the provider catalogue"

  # Model selection is a field of the subscription policy the edit leaves.
  defp selection_target(backend, %{"model_selection" => _} = params) do
    if is_map(Map.get(params, "subscription", backend["subscription"])),
      do: :ok,
      else:
        {:error,
         "model_selection applies to a subscription connection: give a subscription policy too."}
  end

  defp selection_target(_backend, _params), do: :ok

  defp credential_text(%{"secret" => name}), do: "credential #{name}"
  defp credential_text(%{"env" => var}), do: "environment variable #{var}"
  defp credential_text(auth) when is_binary(auth), do: "authentication #{auth}"
  defp credential_text(_auth), do: "configured credential"

  @impl true
  def apply(scope, %{"id" => id} = params, %{"backend" => id, "revision" => revision})
      when is_binary(revision) do
    with {:ok, backend} <- existing(Connections.stored_document(), id),
         :ok <- selection_target(backend, params),
         {:ok, _document} <-
           GatewayChanges.update_provider(
             scope,
             id,
             GatewayChanges.plan_edit(backend, params),
             revision,
             mode: :plan
           ) do
      {:ok, %{summary: "Changed provider #{id}."}}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  defp existing(document, id) do
    case GatewayChanges.backend(document, id) do
      nil -> {:error, "No provider has the ID #{id}."}
      backend -> {:ok, backend}
    end
  end

  defp message(reason) when is_binary(reason), do: reason
  defp message({:invalid_field, _field, reason}) when is_binary(reason), do: reason
  defp message(:forbidden), do: "This needs current permission to configure the gateway."
  defp message(:stale_revision), do: "The provider changed since this was planned."

  defp message(_reason),
    do: "The provider could not be changed. Check its endpoint and credential."
end
