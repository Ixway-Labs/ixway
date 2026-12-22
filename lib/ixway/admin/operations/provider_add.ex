defmodule Ixway.Admin.Operations.ProviderAdd do
  @moduledoc """
  Add a provider whose key was entered on a credential-entry page or names an
  environment variable, or a server of your own that takes no key.

  Tier 2. See `Ixway.Admin.Operation`.

  The arguments name the credential and never carry it: `secret` is a stored
  provider secret (a credential-entry page creates one), and `env` is an
  environment variable, on a self-run install only, that resolves now.
  `unauthenticated: true` sends no credential at all, as the wizard's "No
  authentication" does, for a server such as LM Studio or Ollama that accepts
  unauthenticated requests; it needs that server's `base_url`. The
  description states the host that will receive the traffic and whether a
  credential goes with it. On a managed install that host must pass `Ixway.EgressGuard`
  at planning and again at apply.

  `class` declares one quality class for every listed model, as the
  wizard's model step does, so a routing profile later in the same plan can
  list them.

  It commits through `Ixway.Operator.GatewayChanges.add_provider/3`, as the
  Add-provider wizard does, fenced on the id still being free. It does not
  fence on the whole topology document: the connection is re-validated
  against the locked document at apply, so a plan's own earlier topology
  operations do not make it stale. It is described against the topology the
  plan's earlier operations leave (`describe/3`), and `topology/2` lets later
  operations see the connection it adds.
  """
  @behaviour Ixway.Admin.Operation

  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.SubscriptionPolicy
  alias Ixway.Operator.{GatewayChanges, GatewayEditor}

  @id ~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/
  @provider ~r/\A[a-z0-9][a-z0-9_]{0,40}\z/
  @fields ~w(id provider transport_provider base_url api_prefix label dialect models class secret env unauthenticated auth_scheme subscription)
  @classes ~w(light standard frontier)

  @impl true
  def kind, do: "provider.add"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Add a provider connection. Name a stored provider secret (from request_credential_entry), " <>
        "on a self-run install an environment variable, or set unauthenticated for a server of " <>
        "your own that takes no key; never pass a key. An optional subscription object " <>
        "configures its product type, plan, quota source, pause and allowance identity."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["id", "provider"],
      "properties" => %{
        "id" => %{
          "type" => "string",
          "description" => "New backend ID: lowercase letters, digits, '.', '_' or '-'."
        },
        "provider" => %{
          "type" => "string",
          "description" => "Catalogue provider type, such as openai or anthropic."
        },
        "base_url" => %{
          "type" => "string",
          "description" =>
            "For dialect openai_chat, the server root or proxy prefix " <>
              "(for example https://ollama.com); ixway appends api_prefix (default /v1), " <>
              "and a URL already ending in it is accepted as is. " <>
              "For Provider-native format, include the provider's API path. " <>
              "Omit to use the provider's default endpoint."
        },
        "transport_provider" => %{
          "type" => "string",
          "description" => "Registered ReqLLM encoder for an alternate provider wire format."
        },
        "api_prefix" => %{
          "type" => "string",
          "description" =>
            "For dialect openai_chat, the API path when it is not /v1, such as " <>
              "/api/paas/v4 (Z.ai) or /v1beta/openai (Gemini); / for none."
        },
        "label" => %{"type" => "string", "description" => "Display name."},
        "dialect" => %{
          "type" => "string",
          "description" => "Wire format for an OpenAI- or Anthropic-compatible endpoint."
        },
        "models" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Exact model IDs to serve. Omit to follow the provider's catalogue."
        },
        "class" => %{
          "type" => "string",
          "enum" => @classes,
          "description" =>
            "Quality class to declare for every listed model, so routing profiles can use them."
        },
        "secret" => %{
          "type" => "string",
          "description" => "Name of a stored provider secret."
        },
        "env" => %{
          "type" => "string",
          "description" => "Environment variable holding the key (self-run installs only)."
        },
        "unauthenticated" => %{
          "type" => "boolean",
          "description" =>
            "True for a server that accepts requests without a key, such as a local LM Studio " <>
              "or Ollama. Sends no credential; needs base_url."
        },
        "subscription" => SubscriptionPolicy.schema(),
        "auth_scheme" => %{
          "type" => "string",
          "description" => "Authentication scheme. Omit for the provider's recommended one."
        }
      }
    }
  end

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, id} <-
           required(
             args,
             "id",
             @id,
             "Give the backend an ID of lowercase letters, digits, '.', '_' or '-'."
           ),
         {:ok, provider} <-
           required(args, "provider", @provider, "Name a catalogue provider type."),
         {:ok, base_url} <- GatewayChanges.plan_base_url(args["base_url"]),
         :ok <- GatewayChanges.endpoint_path(base_url, provider, args["dialect"]),
         {:ok, models} <- cast_models(args["models"]),
         {:ok, class} <- class(args["class"], models),
         {:ok, credential} <- credential(args, base_url),
         {:ok, optional} <-
           optional_text(args, ~w(label dialect auth_scheme api_prefix transport_provider)),
         {:ok, subscription} <- subscription(args) do
      {:ok,
       %{"id" => id, "provider" => provider, "base_url" => base_url, "models" => models}
       |> Map.merge(class)
       |> Map.merge(credential)
       |> Map.merge(optional)
       |> Map.merge(subscription)}
    end
  end

  def cast(_args), do: {:error, "Pass the provider's fields as an object."}

  defp subscription(%{"subscription" => value}) do
    value = if is_map(value), do: Map.put_new(value, "model_selection", "all"), else: value

    with {:ok, policy} <- SubscriptionPolicy.cast(value),
         do: {:ok, %{"subscription" => policy}}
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

  defp required(args, field, pattern, message) do
    case args[field] do
      value when is_binary(value) ->
        if Regex.match?(pattern, value), do: {:ok, value}, else: {:error, message}

      _ ->
        {:error, message}
    end
  end

  @doc """
  A plan's `models` argument: exact model IDs, without wildcards or commas,
  deduplicated in order. Nil is an empty list. `provider.update` shares it.
  """
  @spec cast_models(models :: term()) :: {:ok, [String.t()]} | {:error, String.t()}
  def cast_models(nil), do: {:ok, []}

  def cast_models(models) when is_list(models) do
    if Enum.all?(models, &(is_binary(&1) and &1 != "" and not String.contains?(&1, ["*", ","]))),
      do: {:ok, Enum.uniq(models)},
      else: {:error, "List exact model IDs, without wildcards."}
  end

  def cast_models(_models), do: {:error, "Give models as a list of model IDs."}

  defp class(nil, _models), do: {:ok, %{}}

  defp class(class, [_ | _]) when class in @classes, do: {:ok, %{"class" => class}}

  defp class(class, []) when class in @classes,
    do: {:error, "List the models a class applies to, or leave class out."}

  defp class(_class, _models), do: {:error, "Give class as light, standard or frontier."}

  defp credential(args, base_url) do
    sources = Enum.filter([args["secret"], args["env"], args["unauthenticated"]], & &1)

    cond do
      length(sources) > 1 ->
        {:error,
         "Name one of a stored secret, an environment variable or unauthenticated, not more."}

      args["unauthenticated"] not in [nil, true, false] ->
        {:error, "Give unauthenticated as true or false."}

      args["unauthenticated"] == true ->
        unauthenticated(args, base_url)

      true ->
        reference(args)
    end
  end

  defp unauthenticated(args, base_url) do
    cond do
      base_url in [nil, ""] ->
        {:error, "A provider without a credential is a server of your own: give its base_url."}

      args["auth_scheme"] ->
        {:error, "auth_scheme applies to a credential; leave it out with unauthenticated."}

      true ->
        {:ok, %{"unauthenticated" => true}}
    end
  end

  defp reference(%{"secret" => secret}) when is_binary(secret) and secret != "",
    do: {:ok, %{"secret" => secret}}

  defp reference(%{"env" => env}) when is_binary(env) and env != "",
    do: {:ok, %{"env" => env}}

  defp reference(_args),
    do:
      {:error,
       "Name the stored provider secret (request_credential_entry creates one), " <>
         "on a self-run install an environment variable, or set unauthenticated: true " <>
         "for a server of your own that accepts requests without a key."}

  defp optional_text(args, fields) do
    Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case args[field] do
        nil -> {:cont, {:ok, acc}}
        value when is_binary(value) -> {:cont, {:ok, Map.put(acc, field, value)}}
        _ -> {:halt, {:error, "Give #{field} as text."}}
      end
    end)
  end

  @impl true
  def permitted?(scope, _params), do: GatewayChanges.permitted?(scope)

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(_scope, params, prior) do
    document = Operations.planned_topology(prior)

    case GatewayChanges.check_provider(connection(params), mode: :plan, document: document) do
      {:ok, backend} -> {:ok, description(params, backend)}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def topology(document, params), do: GatewayEditor.save_backend(document, connection(params))

  defp description(params, backend) do
    host = GatewayChanges.destination_host(backend)
    url = GatewayChanges.destination(backend)

    %{
      label: "Add provider",
      target: params["id"],
      before: "—",
      after:
        "#{params["id"]} → #{url || "provider default"}" <>
          if(backend["subscription"],
            do:
              " · subscription " <>
                SubscriptionPolicy.text(backend["subscription"]),
            else: ""
          ),
      consequences: GatewayChanges.provider_consequences(backend),
      fence: %{"id_free" => params["id"]},
      egress: List.wrap(host)
    }
  end

  @impl true
  def apply(scope, %{"id" => id} = params, %{"id_free" => id}) do
    case GatewayChanges.add_provider(scope, connection(params), mode: :plan) do
      {:ok, _document} -> {:ok, %{summary: "Added provider #{params["id"]}."}}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def apply(_scope, _params, _fence), do: {:error, :stale_revision}

  # The connection form's fields, as the wizard sends them.
  defp connection(params) do
    auth =
      case params do
        %{"secret" => name} -> %{"auth" => "secret", "secret" => name}
        %{"env" => var} -> %{"auth" => "env", "credential_env" => var}
        %{"unauthenticated" => true} -> %{"auth" => "none"}
      end

    %{"label" => "", "dialect" => "", "base_url" => "", "api_prefix" => ""}
    |> Map.merge(Map.take(params, ~w(label dialect base_url api_prefix transport_provider)))
    |> Map.merge(%{
      "id" => params["id"],
      "provider" => params["provider"],
      "engine" => "cloud",
      "models" => Enum.join(params["models"] || [], ", "),
      "auth_scheme" => params["auth_scheme"] || "recommended"
    })
    |> Map.merge(auth)
    |> Map.merge(Map.take(params, ["class"]))
    |> Map.merge(SubscriptionPolicy.form(params))
  end

  defp message(reason) when is_binary(reason), do: reason
  defp message({:invalid_field, _field, reason}) when is_binary(reason), do: reason
  defp message(:forbidden), do: "This needs current permission to configure the gateway."
  defp message(:stale_revision), do: "The gateway topology changed since this was planned."

  defp message(_reason),
    do: "The provider could not be added. Check its ID, endpoint and credential."
end
